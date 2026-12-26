"""Durable daily analytics snapshots and privacy-safe search aggregates (Phase 4).

Both tables are written by atomic dialect upserts so concurrent workers never
double-count or create duplicate rows for the same day and key. Neither table
backfills history it did not observe: `coverage_started_on` is derived from the
earliest row that actually exists.
"""
from __future__ import annotations

import hashlib
import uuid
from datetime import date, datetime

import sqlalchemy as sa

from api.database import Base


class PlatformDailySnapshot(Base):
    """One immutable-in-meaning point-in-time snapshot per UTC calendar day.

    A later capture on the same UTC day refreshes that day's closing row only;
    past days are never overwritten by an automatic run. Category supply is
    kept per snapshot in `category_json` so category supply trends have a real
    historical baseline going forward.
    """

    __tablename__ = "platform_daily_snapshots"

    snapshot_date = sa.Column(sa.Date, primary_key=True)
    total_users = sa.Column(sa.Integer, nullable=False, default=0)
    active_stores = sa.Column(sa.Integer, nullable=False, default=0)
    active_listings = sa.Column(sa.Integer, nullable=False, default=0)
    available_listings = sa.Column(sa.Integer, nullable=False, default=0)
    category_json = sa.Column(sa.JSON, nullable=True)
    source = sa.Column(sa.String(32), nullable=False, default="manual")
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)
    updated_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)


class SearchDailyStat(Base):
    """Aggregated first-page search counts per UTC day and normalized term.

    Never stores raw user-entered strings verbatim without cleaning, user ids,
    phone numbers, email addresses, or pagination repeats (only offset == 0 is
    recorded). `id` is a deterministic hash of (day, kind, term) so even a
    non-upsert fallback converges on one row.
    """

    __tablename__ = "search_daily_stats"

    id = sa.Column(sa.String(64), primary_key=True, default=lambda: uuid.uuid4().hex)
    day = sa.Column(sa.Date, nullable=False, index=True)
    kind = sa.Column(sa.String(16), nullable=False)  # query | category
    term = sa.Column(sa.String(80), nullable=False)
    searches = sa.Column(sa.Integer, nullable=False, default=0)
    zero_result_searches = sa.Column(sa.Integer, nullable=False, default=0)
    sum_results = sa.Column(sa.Integer, nullable=False, default=0)
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)
    updated_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)

    __table_args__ = (
        sa.UniqueConstraint("day", "kind", "term", name="uq_search_daily_day_kind_term"),
        sa.Index("ix_search_daily_kind_day_searches", "kind", "day", "searches"),
    )


def search_stat_id(day: date, kind: str, term: str) -> str:
    raw = f"{day.isoformat()}|{kind}|{term}".encode("utf-8")
    return hashlib.sha256(raw).hexdigest()[:64]
