from datetime import date, datetime, timezone
from typing import Annotated, Literal

from pydantic import AfterValidator, BeforeValidator, BaseModel, ConfigDict, Field, field_validator, model_validator


def safe_ref(value: str) -> str:
    if ".." in value:
        raise ValueError("Invalid reference")
    return value


Ref = Annotated[str, Field(pattern=r"^[a-zA-Z0-9][a-zA-Z0-9_@+.-]{0,127}$"), AfterValidator(safe_ref)]
CoinRef = Annotated[str, Field(pattern=r"^[a-zA-Z0-9][a-zA-Z0-9_@+.~:-]*$")]
CatalogSymbol = Annotated[str, Field(min_length=1)]
NonNegative = Annotated[float, Field(ge=0, allow_inf_nan=False)]


def reject_bool(value):
    if isinstance(value, bool):
        raise ValueError("balance_min must be a non-negative integer")
    return value


BalanceMin = Annotated[int, Field(ge=0), BeforeValidator(reject_bool)]
Positive = Annotated[float, Field(gt=0, allow_inf_nan=False)]
Interval = Literal["7d", "14d", "30d"]
TransferDirection = Literal["inbound", "outbound", "internal", "entity_to_entity", "unknown"]
Level = Literal["important", "normal", "log"]
UTCDateTime = Annotated[datetime, AfterValidator(
    lambda value: value.astimezone(timezone.utc) if value.tzinfo else value.replace(tzinfo=timezone.utc)
)]


class Schema(BaseModel):
    model_config = ConfigDict(extra="forbid", from_attributes=True)


CoinStatus = Literal["supported", "no_match", "ambiguous", "unsupported", "needs_manual_mapping",
                     "unknown_onchain", "excluded", "no_futures", "pending_match", "pending_support", "match_failed"]
Feed = Literal["spot", "alpha"]


class Deployment(Schema):
    feed: Feed
    chain: str
    address: str | None
    deposit_enabled: bool | None
    withdraw_enabled: bool | None

    @model_validator(mode="before")
    @classmethod
    def public_fields(cls, value):
        if isinstance(value, dict):
            return {key: value[key] for key in cls.model_fields if key in value}
        return value


class CoinOut(Schema):
    id: CoinRef
    symbol: str
    pricing_id: Ref | None
    status: CoinStatus
    reason: str | None
    sources: list[Feed]
    deployments: list[Deployment]
    matched_chains: list[str]
    match_failures: int
    last_match_attempt: float | None
    price_check_status: Literal["ok", "mismatch", "no_reference", "stale", "manual"] | None
    price_check_ratio: float | None
    price_checked_at: float | None
    price_check_reason: str | None


class CatalogSettingsInput(Schema):
    failure_limit: Annotated[int, Field(gt=0, strict=True)]
    refresh_retry_seconds: Annotated[int, Field(gt=0, strict=True)]
    price_tolerance_pct: NonNegative | None = None
    price_max_age_seconds: Annotated[int, Field(gt=0, strict=True)] | None = None


class CatalogStatus(Schema):
    status: Literal["validated", "unknown"]
    attempted_at: float | None
    refreshed_at: float | None
    error: str | None


class RematchInput(Schema):
    statuses: list[Literal["no_match"]] = Field(default_factory=lambda: ["no_match"])


class RematchResult(Schema):
    count: int


class FuturesMappingInput(Schema):
    symbol: CatalogSymbol


class FuturesMappingOut(FuturesMappingInput):
    base: CatalogSymbol


class ChainObservationOut(Schema):
    alpha_chain_id: str
    arkham_chains: list[str]
    conflict: bool


class MappingInput(Schema):
    pricing_id: Annotated[str, Field(pattern=r"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$"), AfterValidator(safe_ref)]


class SubscriptionInput(Schema):
    enabled: bool = True


class SubscriptionOut(SubscriptionInput):
    coin_id: str


class AccountInput(Schema):
    status: Literal["active", "paused"] | None = None
    proxy_url: str | None = None
    password: Annotated[str, Field(min_length=1, max_length=256)] | None = None


class AccountCreate(Schema):
    email: Annotated[str, Field(max_length=128, pattern=r"^[a-z0-9][a-z0-9._+-]*@[a-z0-9-]+(\.[a-z0-9-]+)+$")]
    password: Annotated[str, Field(min_length=1, max_length=256)]
    proxy_url: str

    @field_validator("email", mode="before")
    @classmethod
    def normalize_email(cls, value):
        return value.strip().lower() if isinstance(value, str) else value

    @field_validator("email")
    @classmethod
    def validate_email(cls, value):
        return safe_ref(value)


class AccountOut(Schema):
    id: str
    proxy_ref: str
    status: Literal["active", "paused"]
    pause_reason: str | None
    available_at: float
    failures: int
    session_status: Literal["logged_in", "logged_out", "unknown"] | None = None
    session_checked_at: float | None = None
    managed: bool = False
    timezone: str | None = None
    persona: str | None = None
    email: str | None = None
    password: str | None = None
    proxy_url: str | None = None


class AccountSession(Schema):
    status: Literal["logged_in", "logged_out", "unknown"]


class LoginSession(Schema):
    state: Literal["none", "starting", "open", "closed", "failed"]
    path: str | None


class LoginInput(Schema):
    page: Literal["login", "register", "maintenance"] = "login"


class ExclusionInput(Schema):
    reason: Annotated[str, Field(min_length=1)]


class ExclusionOut(ExclusionInput):
    coin_id: CoinRef


PolicyKind = Literal["flag", "tag"]


class CatalogExclusionOut(ExclusionInput):
    kind: PolicyKind
    value: CatalogSymbol


class JobOptions(Schema):
    balance_min: BalanceMin | None = None


class JobInput(Schema):
    kind: Literal["transfers", "coin_catalog", "snapshots", "prices"]
    account_id: Ref | None = None
    coin_id: CoinRef | None = None
    options: JobOptions = Field(default_factory=JobOptions)
    interval_seconds: Positive
    enabled: bool = False

    @model_validator(mode="after")
    def validate_parameters(self):
        if (self.kind == "transfers") != (self.coin_id is not None):
            raise ValueError("only transfer jobs require a coin")
        if (self.kind == "snapshots") != (self.options.balance_min is not None):
            raise ValueError("only snapshots jobs require balance_min")
        if self.kind == "snapshots" and self.account_id is not None:
            raise ValueError("snapshot jobs use any eligible account")
        if self.kind == "prices" and self.account_id is not None:
            raise ValueError("prices jobs do not use an account")
        return self


class JobOut(JobInput):
    id: int
    next_run: float
    wait_reason: str | None
    last_error: str | None


TRANSFER_RULE_CONDITIONS = ("to_labels_include", "from_entities_exclude", "from_labels_exclude", "transfer_after_unix")
REST_ONLY_RULE_CONDITIONS = ("min_usd_exclusive", *TRANSFER_RULE_CONDITIONS)


class RuleConditions(Schema):
    coins_include: list[CoinRef] | None = None
    coins_exclude: list[CoinRef] | None = None
    entities_include: list[str] | None = None
    entities_exclude: list[str] | None = None
    direction: TransferDirection | Literal["increase", "decrease"] | None = None
    min_usd: NonNegative | None = None
    min_balance_change_pct: NonNegative | None = None
    min_units: NonNegative | None = None
    min_usd_exclusive: Annotated[
        NonNegative, Field(description="Require the USD value to be strictly greater than this threshold.")
    ] | None = None
    to_labels_include: Annotated[
        list[str], Field(description="Match one exact, case-sensitive recipient address label.")
    ] | None = None
    from_entities_exclude: Annotated[
        list[str], Field(description="Reject any of these exact sender entity IDs.")
    ] | None = None
    from_labels_exclude: Annotated[
        list[str], Field(description="Reject any of these exact, case-sensitive sender address labels.")
    ] | None = None
    transfer_after_unix: Annotated[
        NonNegative, Field(description="Require a transfer block timestamp strictly after this Unix time in seconds.")
    ] | None = None


class RuleInput(Schema):
    name: Annotated[str, Field(min_length=1)]
    enabled: bool
    source: Literal["transfer", "balance_diff"]
    conditions: RuleConditions
    level: Level
    push: bool
    cooldown_seconds: NonNegative | None = None
    merge_seconds: NonNegative | None = None

    @model_validator(mode="after")
    def validate_source(self):
        direction = self.conditions.direction
        if direction and ((direction in {"increase", "decrease"}) != (self.source == "balance_diff")):
            raise ValueError("direction does not match trigger source")
        if self.source == "transfer" and (self.conditions.min_balance_change_pct is not None or
                                          self.conditions.min_units is not None):
            raise ValueError("balance change threshold requires a balance_diff rule")
        if self.source == "balance_diff" and (self.conditions.min_usd is not None or
                                              self.conditions.min_usd_exclusive is not None):
            raise ValueError("USD thresholds require a transfer rule")
        if self.source != "transfer" and any(getattr(self.conditions, field) is not None
                                             for field in TRANSFER_RULE_CONDITIONS):
            raise ValueError("address conditions and transfer cutoff require a transfer rule")
        return self


class RuleOut(RuleInput):
    id: int


class TransferOut(Schema):
    id: str
    coin_ids: list[str]
    txhash: str | None
    chain: str | None
    from_address: str | None
    to_address: str | None
    from_entity: str | None
    to_entity: str | None
    direction: TransferDirection
    usd: float | None
    time: UTCDateTime
    gap: bool


class TransferFilters(Schema):
    coin_id: CoinRef | None = None
    start: datetime | None = None
    end: datetime | None = None
    min_usd: NonNegative | None = None
    max_usd: NonNegative | None = None
    direction: TransferDirection | None = None
    entity: str | None = None
    address: str | None = None
    chain: str | None = None
    txhash: str | None = None


class DeleteTransfersInput(TransferFilters):
    expected_count: Annotated[int, Field(ge=0, strict=True)]
    all: bool = False


class TransferCount(Schema):
    count: int


class EventOut(Schema):
    id: int
    kind: str
    rule_id: int | None
    coin_id: str | None
    level: Level
    push: bool
    created_at: UTCDateTime
    last_at: UTCDateTime
    count: int
    read_at: UTCDateTime | None
    data: dict


class DeleteEventsInput(Schema):
    ids: list[Annotated[int, Field(gt=0, strict=True)]] = Field(min_length=1, max_length=1000, json_schema_extra={"uniqueItems": True})

    @field_validator("ids")
    @classmethod
    def unique_ids(cls, value):
        if len(value) != len(set(value)):
            raise ValueError("Event IDs must be unique")
        return value


class DeleteEventsResult(Schema):
    deleted: int


class ReadInput(Schema):
    read: bool


class BalancePoint(Schema):
    at: UTCDateTime
    entity_id: str
    entity_name: str | None
    balance_unit: float | None


class BalanceSnapshot(Schema):
    at: UTCDateTime
    truncated: bool


class BalanceCurve(Schema):
    coin_id: str
    snapshots: list[BalanceSnapshot]
    series: dict[str, list[BalancePoint]]


class SnapshotCoinOut(Schema):
    id: str
    symbol: str
    last_captured_at: UTCDateTime | None
    snapshot_count: int
    price: float | None
    change_24h_percent: float | None
    price_at: UTCDateTime | None
    boost_until: UTCDateTime | None
    boost_interval_seconds: int | None
    holdings_units: float | None
    change_1d_units: float | None
    change_1d_percent: float | None
    change_3d_units: float | None
    change_3d_percent: float | None
    change_7d_units: float | None
    change_7d_percent: float | None


class SnapshotOut(Schema):
    id: int
    created_at: UTCDateTime
    interval: Interval
    truncated: bool


class EntityRef(Schema):
    id: str
    name: str | None
    entity_type: str | None


class SnapshotRowOut(Schema):
    entity_id: str
    entity_name: str | None
    entity_type: str | None
    balance_unit: float | None
    balance_usd: float | None
    prev_balance_unit: float | None
    prev_balance_usd: float | None


class SnapshotDetail(SnapshotOut):
    rows: list[SnapshotRowOut]
