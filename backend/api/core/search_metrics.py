"""Privacy-safe public search trend aggregation (Phase 4).

Records first-page (offset == 0) buyer searches and category filters into
`search_daily_stats` via an atomic dialect upsert in its **own** short-lived
session, so recording analytics never commits, rolls back or delays a caller's
transaction beyond a 2-second cap — and never breaks public search on failure.
"""
from __future__ import annotations

import asyncio
import logging
import re
from datetime import date, datetime
from typing import Optional

from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.database import AsyncSessionLocal
from api.models.analytics_snapshot import SearchDailyStat, search_stat_id

_log = logging.getLogger(__name__)

MAX_TERM_LEN = 60
MAX_CATEGORY_LEN = 80
MAX_WORDS = 12
_URL_RE = re.compile(r"(https?://|www\.|\.com\b|\.co\.ke\b)", re.IGNORECASE)
# Any run of 7+ digits allowing spaces/dashes/parentheses in between (phone numbers).
_PHONE_RUN_RE = re.compile(r"\d[\d\s().\-]{6,}\d")


def clean_query_term(raw: Optional[str]) -> Optional[str]:
    """Normalize a search query for trend counts, rejecting PII-shaped text.

    Returns None for empty/short strings, emails (@), URLs/domains, phone-number
    sequences, or sentences longer than 12 words. Truncates to 60 characters.
    """
    if not raw:
        return None
    text = " ".join(raw.strip().lower().split())
    if len(text) < 2:
        return None
    # Strip control characters.
    text = "".join(ch for ch in text if ch.isprintable())
    if not text or len(text) < 2:
        return None
    if "@" in text or _URL_RE.search(text) or _PHONE_RUN_RE.search(text):
        return None
    if len(text.split()) > MAX_WORDS:
        return None
    return text[:MAX_TERM_LEN].strip()


def clean_category_term(raw: Optional[str]) -> Optional[str]:
    if not raw:
        return None
    text = " ".join(raw.strip().lower().split())
    text = "".join(ch for ch in text if ch.isprintable())
    if len(text) < 1 or "@" in text or _URL_RE.search(text):
        return None
    return text[:MAX_CATEGORY_LEN]


async def _upsert_increment(
    db: AsyncSession, *, day: date, kind: str, term: str, zero: int, result_count: int, now: datetime
) -> None:
    values = {
        "id": search_stat_id(day, kind, term),
        "day": day,
        "kind": kind,
        "term": term,
        "searches": 1,
        "zero_result_searches": zero,
        "sum_results": result_count,
        "created_at": now,
        "updated_at": now,
    }
    dialect = db.get_bind().dialect.name
    if dialect == "postgresql":
        from sqlalchemy.dialects.postgresql import insert as pg_insert

        stmt = pg_insert(SearchDailyStat).values(**values)
        stmt = stmt.on_conflict_do_update(
            index_elements=["day", "kind", "term"],
            set_={
                "searches": SearchDailyStat.searches + stmt.excluded.searches,
                "zero_result_searches": SearchDailyStat.zero_result_searches + stmt.excluded.zero_result_searches,
                "sum_results": SearchDailyStat.sum_results + stmt.excluded.sum_results,
                "updated_at": now,
            },
        )
        await db.execute(stmt)
    elif dialect == "sqlite":
        from sqlalchemy.dialects.sqlite import insert as sqlite_insert

        stmt = sqlite_insert(SearchDailyStat).values(**values)
        stmt = stmt.on_conflict_do_update(
            index_elements=["day", "kind", "term"],
            set_={
                "searches": SearchDailyStat.searches + stmt.excluded.searches,
                "zero_result_searches": SearchDailyStat.zero_result_searches + stmt.excluded.zero_result_searches,
                "sum_results": SearchDailyStat.sum_results + stmt.excluded.sum_results,
                "updated_at": now,
            },
        )
        await db.execute(stmt)
    else:
        row = (await db.execute(
            select(SearchDailyStat).where(
                SearchDailyStat.day == day,
                SearchDailyStat.kind == kind,
                SearchDailyStat.term == term,
            )
        )).scalar_one_or_none()
        if row is None:
            db.add(SearchDailyStat(**values))
        else:
            row.searches = int(row.searches or 0) + 1
            row.zero_result_searches = int(row.zero_result_searches or 0) + zero
            row.sum_results = int(row.sum_results or 0) + result_count
            row.updated_at = now
    await db.flush()


async def record_search_observation(
    *, search: Optional[str], category: Optional[str], result_count: int, day: Optional[date] = None
) -> None:
    """Persist one first-page search observation in an isolated session."""
    query = clean_query_term(search)
    cat = clean_category_term(category)
    if query is None and cat is None:
        return
    day = day or datetime.utcnow().date()
    result_count = max(0, int(result_count or 0))
    zero = 1 if result_count == 0 else 0
    now = datetime.utcnow()

    async def _write() -> None:
        async with AsyncSessionLocal() as session:
            if query is not None:
                await _upsert_increment(
                    session, day=day, kind="query", term=query,
                    zero=zero, result_count=result_count, now=now,
                )
            if cat is not None:
                await _upsert_increment(
                    session, day=day, kind="category", term=cat,
                    zero=zero, result_count=result_count, now=now,
                )
            await session.commit()

    try:
        await asyncio.wait_for(_write(), timeout=2.0)
    except Exception as exc:  # noqa: BLE001 - analytics must never break search
        # Log only the exception type: raw messages or args could contain the query.
        _log.warning("[search-metrics] recording skipped (%s)", type(exc).__name__)


def should_record_search(*, offset: int, seller_id: Optional[str], store_id: Optional[str]) -> bool:
    """Only first-page marketplace discovery searches count: not pagination,
    not a seller's own catalogue listing, and not a store page filter."""
    return offset == 0 and seller_id is None and store_id is None


async def search_trends(
    db: AsyncSession, *, start: datetime, end: datetime, prev_start: Optional[datetime] = None, limit: int = 12
) -> dict:
    """Top search terms, zero-result searches and category demand in [start, end).

    Coverage (`coverage_started_on`) is the earliest day actually recorded in
    the table. When no rows exist, failure rates are None — never 0%.
    """
    first_day = (await db.execute(select(func.min(SearchDailyStat.day)))).scalar()

    def _day_filter(d0, d1, *, inclusive_end=True):
        # `day` is a calendar Date column while the window ends at `now` (mid-day).
        # Use inclusive end date for the live window and exclusive end date for
        # the preceding comparison window [prev_start, start).
        end_op = (SearchDailyStat.day <= d1.date()) if inclusive_end else (SearchDailyStat.day < d1.date())
        return [SearchDailyStat.day >= d0.date(), end_op]

    async def _top(kind: str, order_col, d0: datetime, d1: datetime, *, inclusive_end: bool = True):
        stmt = (
            select(
                SearchDailyStat.term,
                func.sum(SearchDailyStat.searches).label("searches"),
                func.sum(SearchDailyStat.zero_result_searches).label("zeros"),
                func.sum(SearchDailyStat.sum_results).label("sum_results"),
            )
            .where(SearchDailyStat.kind == kind, *_day_filter(d0, d1, inclusive_end=inclusive_end))
            .group_by(SearchDailyStat.term)
            .order_by(order_col)
            .limit(limit)
        )
        out = []
        for term, searches, zeros, sum_results in (await db.execute(stmt)).all():
            s = int(searches or 0)
            z = int(zeros or 0)
            out.append({
                "term": term,
                "searches": s,
                "zero_result_searches": z,
                "zero_result_rate": round(z / s * 100, 2) if s else None,
                "avg_results": round(int(sum_results or 0) / s, 2) if s else None,
            })
        return out

    query_rows = await _top("query", func.sum(SearchDailyStat.searches).desc(), start, end)
    zero_order = func.sum(SearchDailyStat.zero_result_searches).desc()
    zero_rows_all = await _top("query", zero_order, start, end)
    zero_rows = sorted(
        [r for r in zero_rows_all if r["zero_result_searches"] > 0],
        key=lambda r: (-r["zero_result_searches"], -r["searches"]),
    )[:limit]

    cat_rows = await _top("category", func.sum(SearchDailyStat.searches).desc(), start, end)
    prev_cat_rows = (
        await _top("category", func.sum(SearchDailyStat.searches).desc(), prev_start, start, inclusive_end=False)
        if prev_start is not None else []
    )
    prev_map = {r["term"]: r["searches"] for r in prev_cat_rows}

    prev_query_total = 0
    prev_zero_total = 0
    if prev_start is not None:
        prow = (await db.execute(
            select(
                func.coalesce(func.sum(SearchDailyStat.searches), 0),
                func.coalesce(func.sum(SearchDailyStat.zero_result_searches), 0),
            ).where(SearchDailyStat.kind == "query", *_day_filter(prev_start, start, inclusive_end=False))
        )).one()
        prev_query_total, prev_zero_total = int(prow[0] or 0), int(prow[1] or 0)

    totals_row = (await db.execute(
        select(
            func.coalesce(func.sum(SearchDailyStat.searches), 0),
            func.coalesce(func.sum(SearchDailyStat.zero_result_searches), 0),
        ).where(SearchDailyStat.kind == "query", *_day_filter(start, end))
    )).one()
    total_queries = int(totals_row[0] or 0)
    total_zeros = int(totals_row[1] or 0)
    has_rows = first_day is not None

    return {
        "coverage_started_on": first_day.isoformat() if first_day is not None else None,
        "available": has_rows,
        "total_searches": total_queries if has_rows else None,
        "previous_searches": prev_query_total if (has_rows and prev_start is not None) else None,
        "zero_result_searches": total_zeros if has_rows else None,
        "zero_result_rate_pct": (round(total_zeros / total_queries * 100, 2) if total_queries else (0.0 if has_rows else None)),
        "previous_zero_result_searches": prev_zero_total if (has_rows and prev_start is not None) else None,
        "top_queries": query_rows,
        "zero_result_queries": zero_rows,
        "categories": [
            {
                **r,
                "previous_searches": prev_map.get(r["term"]) if prev_start is not None else None,
            }
            for r in cat_rows
        ],
        "definitions": {
            "scope": "First-page (offset=0) marketplace searches with a search term or category, excluding seller/store catalogue views.",
            "zero_result_rate_pct": "Share of recorded first-page search terms that returned 0 items. Null when search analytics have not been collected yet.",
            "avg_results": "Mean result count recorded for that term (total when with_total was requested, otherwise first-page count).",
        },
    }
