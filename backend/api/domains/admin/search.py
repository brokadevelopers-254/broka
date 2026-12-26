"""GET /admin/search — bounded, permission-aware global search for the palette.

Every record group is queried only when the caller holds that workspace's read
permission (checked against the live permission set on `AdminActor`), and each
query uses LIMIT per_group + 1 so the browser never loads whole datasets to
search them. Items carry identifying metadata and a dashboard deep link.
"""
from __future__ import annotations

from datetime import datetime
from typing import Optional

from fastapi import APIRouter, Depends, Query
from sqlalchemy import desc, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.admin_security import AdminActor, require_actor_permission
from api.core.permissions import Permission
from api.core.timeutil import to_naive_utc
from api.database import AuditLog, Listing, User, get_db
from api.models.dispute import DisputeCase
from api.models.feedback import UserFeedback
from api.models.store import Store
from api.models.store_order import StoreOrder

router = APIRouter()

PERM = Permission


def _has_any(actor: AdminActor, *perms: Permission) -> bool:
    return any(actor.has_permission(p) for p in perms)


def _iso(value: Optional[datetime]) -> Optional[str]:
    if value is None:
        return None
    return to_naive_utc(value).isoformat() + "Z"


def _status_text(value) -> str:
    if value is None:
        return "unknown"
    return str(getattr(value, "value", value))


@router.get("/search")
async def global_search(
    q: str = Query(..., min_length=2, max_length=100),
    per_group: int = Query(4, ge=1, le=8),
    actor: AdminActor = Depends(require_actor_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    needle = " ".join(q.split()).strip()
    term = f"%{needle}%"
    groups: list[dict] = []
    restricted: list[str] = []

    def include(key: str, label: str, allowed: bool, items: list[dict], has_more: bool = False):
        if allowed:
            groups.append({"key": key, "label": label, "items": items[:per_group], "has_more": has_more})
        else:
            restricted.append(label)

    # ── Users (admin user directory permission) ─────────────────────────
    if _has_any(actor, PERM.MANAGE_USERS):
        rows = list((await db.execute(
            select(User).where(or_(
                User.name.ilike(term), User.phone.ilike(term),
                User.email.ilike(term), User.nickname.ilike(term),
                User.business_name.ilike(term), User.id == needle,
            )).order_by(desc(User.created_at)).limit(per_group + 1)
        )).scalars().all())
        items = [{
            "id": u.id, "title": u.name or u.nickname or u.email or u.phone or u.id[:10],
            "subtitle": " · ".join(x for x in (u.phone, u.email, f"id {u.id[:8]}") if x)[:140],
            "badge": u.account_status or "active",
            "href": f"/users/{u.id}",
        } for u in rows]
        include("users", "Users", True, items, len(rows) > per_group)
    else:
        include("users", "Users", False, [])

    # ── Shops ───────────────────────────────────────────────────────────
    if _has_any(actor, PERM.VIEW_STORES, PERM.MANAGE_STORES):
        rows = list((await db.execute(
            select(Store).where(Store.deleted_at.is_(None), or_(
                Store.name.ilike(term), Store.slug.ilike(term), Store.id == needle,
            )).order_by(desc(Store.created_at)).limit(per_group + 1)
        )).scalars().all())
        items = [{
            "id": s.id, "title": s.name, "subtitle": f"{s.slug}" + (f" · {s.category}" if s.category else ""),
            "badge": "suspended" if s.admin_status == "suspended" else "active",
            "href": f"/stores/{s.id}",
        } for s in rows]
        include("stores", "Shops", True, items, len(rows) > per_group)
    else:
        include("stores", "Shops", False, [])

    # ── Listings ────────────────────────────────────────────────────────
    if _has_any(actor, PERM.VIEW_LISTINGS, PERM.MODERATE_LISTINGS):
        rows = list((await db.execute(
            select(Listing).where(or_(
                Listing.name.ilike(term), Listing.id == needle,
            )).order_by(desc(Listing.created_at)).limit(per_group + 1)
        )).scalars().all())
        items = [{
            "id": l.id, "title": l.name,
            "subtitle": f"KES {l.price:,.0f}" + (f" · {l.location_county}" if l.location_county else "") + (f" · {l.category}" if l.category else ""),
            "badge": _status_text(l.status), "href": f"/listings/{l.id}",
        } for l in rows]
        include("listings", "Listings", True, items, len(rows) > per_group)
    else:
        include("listings", "Listings", False, [])

    # ── Store orders ────────────────────────────────────────────────────
    if _has_any(actor, PERM.VIEW_ORDERS, PERM.INVESTIGATE_ORDERS):
        conditions = [
            or_(StoreOrder.reference.ilike(term), StoreOrder.id == needle,
                StoreOrder.buyer_id == needle, StoreOrder.seller_id == needle),
        ]
        rows = list((await db.execute(
            select(StoreOrder).where(*conditions).order_by(desc(StoreOrder.created_at)).limit(per_group + 1)
        )).scalars().all())
        items = [{
            "id": o.id, "title": f"Order {o.reference}",
            "subtitle": (f"Total KES {o.total_minor / 100:,.0f}" if o.total_minor is not None else "Price not yet agreed"),
            "badge": o.status, "href": f"/orders/{o.id}",
        } for o in rows]
        include("orders", "Orders", True, items, len(rows) > per_group)
    else:
        include("orders", "Orders", False, [])

    # ── Complaints ──────────────────────────────────────────────────────
    if _has_any(actor, PERM.VIEW_FEEDBACK, PERM.MANAGE_FEEDBACK):
        rows = list((await db.execute(
            select(UserFeedback).where(or_(
                UserFeedback.subject.ilike(term), UserFeedback.id == needle,
            )).order_by(desc(UserFeedback.created_at)).limit(per_group + 1)
        )).scalars().all())
        items = [{
            "id": c.id, "title": c.subject,
            "subtitle": f"{c.kind} · {c.category} · id {c.id[:8]}",
            "badge": c.status, "href": f"/complaints?id={c.id}",
        } for c in rows]
        include("complaints", "Complaints", True, items, len(rows) > per_group)
    else:
        include("complaints", "Complaints", False, [])

    # ── Disputes (id or deal reference) ──────────────────────────────────
    if _has_any(actor, PERM.VIEW_ALL_DISPUTES):
        deal_term = f"{needle}%"
        rows = list((await db.execute(
            select(DisputeCase).where(or_(
                DisputeCase.id == needle, DisputeCase.deal_id == needle,
                DisputeCase.deal_id.ilike(deal_term),
            )).order_by(desc(DisputeCase.created_at)).limit(per_group + 1)
        )).scalars().all())
        items = [{
            "id": d.id, "title": f"Dispute · deal {d.deal_id[:10]}",
            "subtitle": f"{str(d.dispute_type or 'case').replace('_', ' ')} · {d.id[:8]}",
            "badge": _status_text(d.state), "href": f"/disputes/{d.id}",
        } for d in rows]
        include("disputes", "Disputes", True, items, len(rows) > per_group)
    else:
        include("disputes", "Disputes", False, [])

    # ── Payments (normalized cross-provider projection, same as /payments) ─
    if _has_any(actor, PERM.VIEW_TRANSACTIONS):
        from api.domains.admin.router import _payment_union
        u = _payment_union()
        rows = (await db.execute(
            select(u).where(or_(
                u.c.reference.ilike(term), u.c.id == needle, u.c.deal_id == needle,
            )).order_by(u.c.created_at.desc()).limit(per_group + 1)
        )).mappings().all()
        items = [{
            "id": str(r["id"]),
            "title": str(r["reference"] or r["id"]),
            "subtitle": f"{str(r['purpose'] or '').replace('_', ' ')} · KES {float(r['amount'] or 0):,.0f} · {r['source']}",
            "badge": str(r["status"]),
            "href": f"/payments?search={r['reference']}" if r["reference"] else "/payments",
        } for r in rows]
        include("payments", "Payments", True, items, len(rows) > per_group)
    else:
        include("payments", "Payments", False, [])

    # ── Escrow providers (catalogue + stored rows, bounded catalogue size) ─
    if _has_any(actor, PERM.VIEW_ESCROW_PROVIDERS, PERM.MANAGE_ESCROW_PROVIDERS):
        from api.domains.escrow_directory import repository
        records = await repository.all_records(db)
        lowered = needle.lower()
        matched = [
            r for r in records
            if lowered in str(r.get("id", "")).lower()
            or lowered in str(r.get("display_name", "")).lower()
            or lowered in str((r.get("identity") or {}).get("canonical_domain", "")).lower()
        ]
        matched.sort(key=lambda r: (str(r.get("status")) != "approved", str(r.get("display_name", ""))))
        items = [{
            "id": str(r.get("id")), "title": str(r.get("display_name") or r.get("id")),
            "subtitle": str((r.get("identity") or {}).get("canonical_domain") or ""),
            "badge": str(r.get("status") or "draft"),
            "href": f"/escrow-providers?selected={r.get('id')}",
        } for r in matched[:per_group + 1]]
        include("escrow_providers", "Escrow providers", True, items, len(matched) > per_group)
    else:
        include("escrow_providers", "Escrow providers", False, [])

    # ── Administrative records (audit trail) ────────────────────────────
    if _has_any(actor, PERM.VIEW_AUDIT_LOGS):
        rows = list((await db.execute(
            select(AuditLog).where(or_(
                AuditLog.action.ilike(term), AuditLog.resource_id == needle,
                AuditLog.resource_type == needle,
            )).order_by(desc(AuditLog.created_at)).limit(per_group + 1)
        )).scalars().all())
        items = [{
            "id": a.id, "title": a.action.replace("_", " "),
            "subtitle": f"{a.resource_type} {a.resource_id[:12]} · {_iso(a.created_at)[:16].replace('T', ' ')}",
            "badge": "audit",
            "href": f"/audit-logs?resource_id={a.resource_id}",
        } for a in rows]
        include("audit_logs", "Administrative records", True, items, len(rows) > per_group)
    else:
        include("audit_logs", "Administrative records", False, [])

    # Never return noisy empty groups for the palette; report restricted names
    # separately so the UI can explain why some entity types are absent.
    non_empty = [g for g in groups if g["items"]]
    return {
        "query": needle,
        "generated_at": datetime.utcnow().isoformat() + "Z",
        "groups": non_empty,
        "searched_groups": [g["label"] for g in groups],
        "restricted_groups": restricted,
    }
