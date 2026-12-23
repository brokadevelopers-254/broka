"""Reviews Service v5.0

A review is a buyer's word on a seller - and, when the product was sold
through a store, on that store too. It is the account of someone who dealt
with the seller, not an opinion anyone may post.

WHO MAY REVIEW (2026-12-14):
  * the buyer of a deal with the seller, one review per deal; or
  * a buyer who has had a conversation with the seller and has no deal
    with them: once per seller.

From 2026-10-22 only a deal counted. That rule was written for a BROKA
where buyers paid through the app, so a Deal row marked every real sale;
with payments outside the app, nothing creates one, and no buyer could
review anyone. A conversation counts again, but only a real one: in one
thread - about one of the seller's listings, or with their shop - the buyer
wrote and the seller answered (_conversations). Before 2026-10-22 one
message from the buyer was enough, so any account could say "hi" and post
a comment: the random review the deal rule was there to stop. A seller who
never answered has not dealt with that buyer.

A conversation review through POST /reviews/ names no deal and no store
(reviews.deal_id and store_id NULL). It is about the person; it is the shop's
too only when the seller runs exactly one live store (stores/review_scope.py).
A review posted to a specific store's own endpoint (POST /stores/{id}/reviews,
submit_store_review) instead names that store explicitly in reviews.store_id,
so it belongs to the shop the buyer actually talked to or bought from even
when the owner runs several shops.

WHY NOT "COMPLETED": BROKA holds no money while buyers pay sellers
directly, so a deal never reaches released here and requiring it meant
nobody could ever review. Every deal status counts except cancelled and
refunded - a deal still agreeing, paid, delivered or in a dispute is one
the buyer was part of, and is often the only public record of what went
wrong (ESCROW_AUDIT.md, STORES_RATING_PLAN.md §2).

Its review row also carries the deal's store (reviews.store_id) so a shop
is rated from its own sales, never from its owner's other shop.

AFTER SUBMISSION: a review is the buyer's account of a deal that happened,
so it is not removed or recomputed because that deal is later cancelled,
refunded or disputed. Deleting it would let one side erase the other's
record by changing the deal's status. Status only decides whether a review
may be WRITTEN (NOT_A_PURCHASE below); moderation, not a status change, is
the only way a review leaves the record.
"""
from __future__ import annotations

import logging
from datetime import datetime
from typing import Optional
from fastapi import HTTPException
from sqlalchemy import and_, exists, func, or_, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import aliased

from api.database import Review, Deal, DealStatus, Listing, NegotiationMessage, User
from api.models.store import Store
from api.core.events import publish, ReviewSubmitted
from api.core.audit import record_audit

logger = logging.getLogger(__name__)

# A deal that was cancelled or refunded is not one the buyer went through
# with: there is nothing to review. Every other status is a deal they were
# part of - including the ones still running, because BROKA never learns
# that a deal completed (buyers pay sellers outside it).
NOT_A_PURCHASE = (DealStatus.cancelled, DealStatus.refunded)
REVIEWABLE_STATUSES = tuple(s for s in DealStatus if s not in NOT_A_PURCHASE)

# A conversation is offered to the app as a reviewable "deal" whose id is
# this prefix and the seller's id, so every installed build - the ones from
# before 2026-10-22 too - reviews it through the screen it already has.
CHAT_REVIEW_PREFIX = "chat:"

# What a conversation's entry says it is, in my_reviewable_deals' "status".
CONVERSATION = "conversation"

# One limit for every surface that writes or displays a review comment.
# The API schema enforces it before the body reaches here; this check is
# what a direct service call gets. A comment over the limit is refused,
# never cut: the buyer wrote those words, and saving half of them would
# publish a sentence they did not write.
MAX_REVIEW_COMMENT = 500

# The storefront's store review form allows up to 1,000 characters. Kept
# separate from MAX_REVIEW_COMMENT: 500 is the tested contract of POST
# /reviews/ and of installed app builds, which still enforce it on theirs.
MAX_STORE_REVIEW_COMMENT = 1000


class ReviewService:
    def __init__(self, db: AsyncSession):
        self.db = db

    async def submit_review(
        self,
        deal_id: str,
        reviewer_id: str,
        rating: int,
        comment: str = "",
        *,
        max_comment: int = MAX_REVIEW_COMMENT,
    ) -> dict:
        if not (1 <= rating <= 5):
            raise HTTPException(status_code=400, detail="Rating must be between 1 and 5")
        text = (comment or "").strip()
        if len(text) > max_comment:
            raise HTTPException(
                status_code=400,
                detail=f"A review comment can be at most {max_comment} characters",
            )
        if deal_id.startswith(CHAT_REVIEW_PREFIX):
            return await self._submit_conversation_review(
                deal_id[len(CHAT_REVIEW_PREFIX):], reviewer_id, rating, text)

        # Validate deal access
        r = await self.db.execute(select(Deal).where(Deal.id == deal_id))
        deal = r.scalar_one_or_none()
        if not deal:
            raise HTTPException(status_code=404, detail="Deal not found")
        if deal.buyer_id != reviewer_id:
            raise HTTPException(status_code=403, detail="Only the buyer can review this deal")
        # A deal an account opened with itself buys nothing; a review from it
        # would be the seller rating themselves.
        if deal.seller_id == reviewer_id:
            raise HTTPException(status_code=403, detail="You can't review yourself")
        if deal.status not in REVIEWABLE_STATUSES:
            raise HTTPException(
                status_code=400,
                detail="That deal was cancelled or refunded, so there is nothing to review")

        if await self._already_reviewed(deal_id, reviewer_id):
            raise HTTPException(status_code=409, detail="You have already reviewed this deal")

        # Attribute the review to the store whose product was sold. This is
        # what lets a store's own rating count only its own deals: a seller
        # with two shops would otherwise have one record lift both. Looked up
        # once, here, from the deal's listing - the review never carries a
        # store chosen by the caller.
        listing = (await self.db.execute(
            select(Listing.id, Listing.store_id, Listing.seller_id, Store.owner_id)
            .outerjoin(Store, Store.id == Listing.store_id)
            .where(Listing.id == deal.listing_id)
        )).first() if deal.listing_id else None
        listing_store = None
        if listing is not None:
            # Both relationships must agree with the deal: the listing has to
            # belong to the seller, and any shop on it has to belong to that
            # seller too. A listing can carry a stale or tampered store_id;
            # trusting it would put the review on a stranger's shop even
            # though the listing itself names the right seller.
            if (listing.seller_id == deal.seller_id
                    and (listing.store_id is None or listing.owner_id == deal.seller_id)):
                listing_store = listing.store_id
            else:
                # A deal naming another seller's listing, or a listing naming
                # another owner's shop, is corrupt or tampered data. Keep the
                # buyer's review of the person they dealt with, but do not let
                # it land on a shop neither side traded through. This is a
                # data-integrity alarm, not a normal path; repair the row
                # rather than guessing a shop.
                logger.warning(
                    "[reviews] deal %s listing %s seller/store owner mismatch "
                    "(listing seller %s, store owner %s, deal seller %s)",
                    deal.id, listing.id, listing.seller_id,
                    listing.owner_id, deal.seller_id,
                )

        return await self._save(Review(
            deal_id=deal_id,
            reviewer_id=reviewer_id,
            seller_id=deal.seller_id,
            store_id=listing_store,
            rating=rating,
            comment=text,
        ))

    async def _submit_conversation_review(
        self, seller_id: str, reviewer_id: str, rating: int, text: str,
    ) -> dict:
        """A review of a seller the reviewer has had a conversation with and
        has no deal with: once per seller (uq_reviews_seller_reviewer_nodeal)."""
        if not seller_id or seller_id == reviewer_id:
            raise HTTPException(status_code=403, detail="You can't review yourself")
        if await self.db.get(User, seller_id) is None:
            raise HTTPException(status_code=404, detail="Seller not found")
        if await self._reviewed_without_deal(seller_id, reviewer_id):
            raise HTTPException(status_code=409, detail="You have already reviewed this seller")
        # One buyer, one say about a seller: with a deal, it is the deal
        # that is reviewed. A conversation review on top would count the
        # same buyer twice in the seller's average.
        if await self._dealt_with(reviewer_id, seller_id):
            raise HTTPException(
                status_code=409,
                detail="You have a deal with this seller - review it from that deal")
        if seller_id not in await self._conversations(reviewer_id, seller_id=seller_id):
            raise HTTPException(
                status_code=403,
                detail="You can review a seller once you've talked with them in BROKA "
                       "and they've answered you")
        return await self._save(Review(
            deal_id=None,
            reviewer_id=reviewer_id,
            seller_id=seller_id,
            store_id=None,
            rating=rating,
            comment=text,
        ), duplicate="You have already reviewed this seller")

    async def submit_store_review(
        self,
        store_id: str,
        reviewer_id: str,
        rating: int,
        comment: str = "",
    ) -> dict:
        """A review of one store from its storefront details page or chat prompt.

        A buyer with an unreviewed deal made through THIS store reviews that
        deal (the row names deal_id and store_id, one review per deal, as on
        POST /reviews/). A buyer with no unreviewed deal can review from a
        real conversation with THIS store - its shop-wide thread or a thread
        about one of its products where they wrote and the owner answered -
        and that row carries store_id explicitly so it lands on the shop they
        actually dealt with even when the owner runs several stores.

        Duplicate rules held by the database as well as the pre-checks:
          * one review per deal per buyer (uq_reviews_deal_reviewer);
          * one review without a deal per seller per buyer
            (uq_reviews_seller_reviewer_nodeal);
          * once any review of theirs names this store, a further store-form
            review is refused (409) rather than letting one buyer count twice
            on the same shop's average.
        """
        if not (1 <= rating <= 5):
            raise HTTPException(status_code=400, detail="Rating must be between 1 and 5")
        text = (comment or "").strip()
        if len(text) > MAX_STORE_REVIEW_COMMENT:
            raise HTTPException(
                status_code=400,
                detail=f"A review comment can be at most {MAX_STORE_REVIEW_COMMENT} characters",
            )
        store = (await self.db.execute(
            select(Store).where(Store.id == store_id, Store.deleted_at.is_(None))
        )).scalar_one_or_none()
        if store is None or not store.owner_id:
            raise HTTPException(status_code=404, detail="Store not found")
        if store.owner_id == reviewer_id:
            raise HTTPException(status_code=403, detail="You can't review your own store")

        unreviewed = [
            d for d in await self._reviewable_deals(
                reviewer_id, seller_id=store.owner_id, store_id=store.id)
            if not d["already_reviewed"]
        ]
        if unreviewed:
            # Reuse the deal review path: it re-checks status, buyer, seller
            # and listing->store attribution, and refreshes both ratings.
            return await self.submit_review(
                deal_id=unreviewed[0]["deal_id"], reviewer_id=reviewer_id,
                rating=rating, comment=text,
                max_comment=MAX_STORE_REVIEW_COMMENT,
            )

        # Only now that no unreviewed deal is left, refuse a repeat on this
        # store or a second no-deal review of the same seller.
        already_on_store = (await self.db.execute(
            select(Review.id).where(
                Review.reviewer_id == reviewer_id,
                or_(
                    Review.store_id == store.id,
                    and_(
                        Review.deal_id.isnot(None),
                        Review.deal_id.in_(
                            select(Deal.id)
                            .join(Listing, Listing.id == Deal.listing_id)
                            .where(Listing.store_id == store.id)
                        ),
                    ),
                ),
            ).limit(1)
        )).first() is not None
        if already_on_store or await self._reviewed_without_deal(store.owner_id, reviewer_id):
            raise HTTPException(status_code=409, detail="You have already reviewed this store")

        if not await self._has_store_conversation(reviewer_id, store):
            raise HTTPException(
                status_code=403,
                detail="You can review this store once you've talked with them in BROKA "
                       "and they've answered you",
            )
        return await self._save(Review(
            deal_id=None,
            reviewer_id=reviewer_id,
            seller_id=store.owner_id,
            store_id=store.id,
            rating=rating,
            comment=text,
        ), duplicate="You have already reviewed this store")

    async def _has_store_conversation(self, buyer_id: str, store: Store) -> bool:
        """True when the buyer wrote and the store's owner answered them in
        this store's own thread or in a thread about one of this store's
        products (the same real-conversation rule as _conversations, tied to
        THIS shop rather than to any shop the owner happens to run)."""
        answer = aliased(NegotiationMessage)
        # visibility-ok: ids only, proving buyer and owner both wrote in the shop thread; no content is read
        shop_thread = (
            select(NegotiationMessage.id)
            .where(
                NegotiationMessage.store_id == store.id,
                NegotiationMessage.listing_id.is_(None),
                NegotiationMessage.buyer_id == buyer_id,
                NegotiationMessage.sender_id == buyer_id,
                exists(select(answer.id).where(
                    answer.store_id == store.id,
                    answer.listing_id.is_(None),
                    answer.buyer_id == buyer_id,
                    answer.sender_id == store.owner_id,
                )),
            )
            .limit(1)
        )
        if (await self.db.execute(shop_thread)).first() is not None:
            return True

        answer2 = aliased(NegotiationMessage)
        # visibility-ok: ids only, proving buyer and owner both wrote on a store listing; no content is read
        product_thread = (
            select(NegotiationMessage.id)
            .join(Listing, Listing.id == NegotiationMessage.listing_id)
            .where(
                Listing.store_id == store.id,
                Listing.seller_id == store.owner_id,
                NegotiationMessage.buyer_id == buyer_id,
                NegotiationMessage.sender_id == buyer_id,
                exists(select(answer2.id).where(
                    answer2.listing_id == NegotiationMessage.listing_id,
                    answer2.buyer_id == buyer_id,
                    answer2.sender_id == store.owner_id,
                )),
            )
            .limit(1)
        )
        return (await self.db.execute(product_thread)).first() is not None

    async def _reviewed_without_deal(self, seller_id: str, reviewer_id: str) -> bool:
        r = await self.db.execute(select(Review.id).where(
            Review.seller_id == seller_id, Review.reviewer_id == reviewer_id,
            Review.deal_id.is_(None)))
        return r.first() is not None

    async def _dealt_with(self, buyer_id: str, seller_id: str) -> bool:
        """The buyer has a deal with the seller that is theirs to review, or
        has reviewed one: their review of this seller is the deal's."""
        reviewed = exists(select(Review.id).where(
            Review.deal_id == Deal.id, Review.reviewer_id == buyer_id))
        r = await self.db.execute(select(Deal.id).where(
            Deal.buyer_id == buyer_id,
            Deal.seller_id == seller_id,
            or_(Deal.status.in_(REVIEWABLE_STATUSES), reviewed),
        ).limit(1))
        return r.first() is not None

    async def _conversations(
        self, buyer_id: str, *, seller_id: Optional[str] = None,
    ) -> dict[str, tuple[str, Optional[datetime]]]:
        """The sellers [buyer_id] has had a conversation with - optionally
        only [seller_id] - each with what it was about and when the buyer
        last wrote: {seller_id: (listing or shop name, time)}.

        A conversation is one thread - about one of the seller's listings,
        or with their shop - where the buyer wrote and the seller wrote back:
        direct messages, messages through Zeno, a photo or a voice note, any
        of them. Zeno's own lines are not the seller's (sender "broker"). A
        stranger's single "hi" is not a conversation, so it earns no review.
        """
        answer = aliased(NegotiationMessage)
        found: dict[str, tuple[str, Optional[datetime]]] = {}

        # visibility-ok: selects listing names and times, and tests that the seller wrote back; no content is read
        on_listings = (
            select(Listing.seller_id, Listing.name, NegotiationMessage.created_at)
            .join(Listing, Listing.id == NegotiationMessage.listing_id)
            .where(
                NegotiationMessage.buyer_id == buyer_id,
                NegotiationMessage.sender_id == buyer_id,
                Listing.seller_id != buyer_id,
                exists(select(answer.id).where(
                    answer.listing_id == NegotiationMessage.listing_id,
                    answer.buyer_id == buyer_id,
                    answer.sender_id == Listing.seller_id,
                )),
            )
        )
        # A shop's own thread: no listing, the shop's owner answering.
        # visibility-ok: selects shop names and times, and tests that the owner wrote back; no content is read
        with_shops = (
            select(Store.owner_id, Store.name, NegotiationMessage.created_at)
            .join(Store, Store.id == NegotiationMessage.store_id)
            .where(
                NegotiationMessage.listing_id.is_(None),
                NegotiationMessage.buyer_id == buyer_id,
                NegotiationMessage.sender_id == buyer_id,
                Store.owner_id != buyer_id,
                exists(select(answer.id).where(
                    answer.store_id == NegotiationMessage.store_id,
                    answer.listing_id.is_(None),
                    answer.buyer_id == buyer_id,
                    answer.sender_id == Store.owner_id,
                )),
            )
        )
        if seller_id:
            on_listings = on_listings.where(Listing.seller_id == seller_id)
            with_shops = with_shops.where(Store.owner_id == seller_id)
        for q in (on_listings, with_shops):
            rows = (await self.db.execute(
                q.order_by(NegotiationMessage.created_at.desc()).limit(500))).all()
            for sid, name, at in rows:
                if not sid:
                    continue
                known = found.get(sid)
                # The newest conversation names what it was about.
                if known is None or (at is not None and (known[1] is None or at > known[1])):
                    found[sid] = (name, at)
        return found

    async def _conversation_entries(
        self, buyer_id: str, *, seller_id: Optional[str], dealt_with: set,
    ) -> list[dict]:
        """One reviewable entry per seller the buyer has had a conversation
        with and has no deal with, newest first, in my_reviewable_deals'
        shape - its deal id CHAT_REVIEW_PREFIX and the seller's id."""
        talked = {
            sid: about for sid, about in
            (await self._conversations(buyer_id, seller_id=seller_id)).items()
            if sid not in dealt_with
        }
        # A deal of theirs that is no longer in the answer above - one
        # reviewed before it was cancelled is - still makes the deal the
        # buyer's review of that seller.
        for sid in list(talked):
            if await self._dealt_with(buyer_id, sid):
                talked.pop(sid)
        if not talked:
            return []
        reviewed = {row[0] for row in (await self.db.execute(
            select(Review.seller_id).where(
                Review.reviewer_id == buyer_id, Review.deal_id.is_(None),
                Review.seller_id.in_(talked)))).all()}
        sellers = {uid: nickname or name for uid, name, nickname in (await self.db.execute(
            select(User.id, User.name, User.nickname).where(User.id.in_(talked)))).all()}
        newest_first = sorted(
            talked.items(), key=lambda kv: kv[1][1] or datetime.min, reverse=True)
        return [{
            "deal_id": f"{CHAT_REVIEW_PREFIX}{sid}",
            "seller_id": sid,
            "seller_name": sellers.get(sid) or "Seller",
            "listing_name": name or "Listing",
            "store_id": None,
            "store_name": None,
            "agreed_price": None,
            "status": CONVERSATION,
            "created_at": at.isoformat() if at else None,
            "completed_at": None,
            "already_reviewed": sid in reviewed,
        } for sid, (name, at) in newest_first]

    async def _sole_store_of(self, owner_id: str) -> Optional[str]:
        """The owner's store when they run exactly one live store - the shop a
        review without a deal also belongs to (stores/review_scope.py)."""
        ids = [row[0] for row in (await self.db.execute(
            select(Store.id).where(Store.owner_id == owner_id, Store.deleted_at.is_(None))
            .limit(2))).all()]
        return ids[0] if len(ids) == 1 else None

    async def _save(self, review: Review, *,
                    duplicate: str = "You have already reviewed this deal") -> dict:
        seller_id, reviewer_id, deal_id = review.seller_id, review.reviewer_id, review.deal_id
        rating = review.rating
        store_id = review.store_id
        # The check above is a courtesy; uq_reviews_deal_reviewer (and, for a
        # review without a deal, uq_reviews_seller_reviewer_nodeal) is the
        # guard. Two submissions sent together (a double tap, two phones)
        # both pass the check, and the second insert fails here - at the
        # flush the rating average triggers, or at commit.
        try:
            self.db.add(review)
            await record_audit(
                self.db, reviewer_id, "review_submitted", "review", "",
                detail=(f"deal_id={deal_id}" if deal_id else "basis=conversation")
                + f" seller_id={seller_id} rating={rating}",
            )
            await self.db.commit()
        except IntegrityError:
            await self.db.rollback()
            raise HTTPException(status_code=409, detail=duplicate)
        await self.db.refresh(review)
        public = self._review_dict(review)
        review_id = review.id

        # User.rating is a legacy cache. Refresh it only after the review is
        # committed, under the user's row lock: two reviews can land at once,
        # and computing the average from inside each writer's transaction
        # made the slower writer store a one-review average over both rows.
        # Public surfaces read reviews/stats.py, so a failure here must not
        # fail the buyer's already-committed review.
        try:
            await self._update_seller_rating(seller_id)
        except Exception as exc:  # noqa: BLE001 - never lose the review
            await self.db.rollback()
            logger.warning("[reviews] seller rating cache refresh failed: %s", exc)

        # The store's number moves the moment a review lands, not the next
        # time the nightly pass happens to run - a seller who just earned a
        # bad review should see it before their next customer does. Failure
        # here must not fail the review: the rating is recomputed nightly
        # regardless, and the buyer's words are already committed. A review
        # without a deal is the shop's when its owner runs only that one.
        if store_id is None and deal_id is None:
            try:
                store_id = await self._sole_store_of(seller_id)
            except Exception as exc:  # noqa: BLE001 - never lose the review
                await self.db.rollback()
                logger.warning("[reviews] sole store lookup failed: %s", exc)
        if store_id:
            try:
                from api.domains.stores.rating import refresh_store_rating
                await refresh_store_rating(self.db, store_id)
            except Exception as exc:  # noqa: BLE001 - never lose the review
                await self.db.rollback()
                logger.warning("[reviews] store rating refresh failed: %s", exc)

        await publish(ReviewSubmitted(
            review_id=review_id,
            deal_id=deal_id or "",
            seller_id=seller_id,
            reviewer_id=reviewer_id,
            rating=rating,
        ))

        return public

    async def _already_reviewed(self, deal_id: str, reviewer_id: str) -> bool:
        r = await self.db.execute(
            select(Review.id).where(Review.deal_id == deal_id, Review.reviewer_id == reviewer_id))
        return r.first() is not None

    async def get_seller_reviews(
        self, seller_id: str, limit: int = 20, offset: int = 0,
    ) -> list[dict]:
        """Newest first, each with the reviewer's public name - the profile
        screen printed "Buyer" on every card without it."""
        return await self._reviews(Review.seller_id == seller_id, limit, offset)

    async def _reviews(self, condition, limit: int, offset: int) -> list[dict]:
        r = await self.db.execute(
            select(Review).where(condition)
            .order_by(Review.created_at.desc())
            .offset(offset).limit(limit)
        )
        reviews = r.scalars().all()
        names: dict[str, str] = {}
        reviewer_ids = {rev.reviewer_id for rev in reviews}
        if reviewer_ids:
            ur = await self.db.execute(
                select(User.id, User.name, User.nickname).where(User.id.in_(reviewer_ids)))
            names = {uid: self._public_name(nickname or name) for uid, name, nickname in ur.all()}
        return [
            {**self._review_dict(rev), "reviewer_name": names.get(rev.reviewer_id, "BROKA buyer")}
            for rev in reviews
        ]

    async def get_summary(self, seller_id: str) -> dict:
        """{avg, count, distribution} over every review of the seller.

        avg is None, not 0 and not the 5.0 User.rating starts at, when there
        are no reviews: a seller nobody has reviewed has no average.
        distribution is keyed "1".."5", the keys JSON can carry."""
        return await self._summary(Review.seller_id == seller_id)

    async def get_store_reviews(
        self, store_id: str, limit: int = 20, offset: int = 0,
        *, owner_id: Optional[str] = None, include_seller_chat: bool = False,
    ) -> list[dict]:
        """The reviews a store's page shows.

        `include_seller_chat` is the sole-store rule (stores/review_scope.py):
        a chat-only review has no listing, so it belongs to the owner's shop
        only when that owner has exactly one. The caller decides, because it
        is the caller that knows how many shops the owner runs. The condition
        itself lives in review_scope, shared with the rating - if the two
        answered "which reviews are this shop's" differently, a shop would
        show five reviews and be rated from three.
        """
        from api.domains.stores.review_scope import store_review_condition
        condition = store_review_condition(
            store_id, owner_id or "", include_seller_chat and bool(owner_id))
        return await self._reviews(condition, limit, offset)

    async def get_store_summary(
        self, store_id: str, *,
        owner_id: Optional[str] = None, include_seller_chat: bool = False,
    ) -> dict:
        """{avg, count, distribution} for one store's reviews."""
        from api.domains.stores.review_scope import store_review_condition
        condition = store_review_condition(
            store_id, owner_id or "", include_seller_chat and bool(owner_id))
        return await self._summary(condition)

    async def _summary(self, condition) -> dict:
        r = await self.db.execute(
            select(Review.rating, func.count(Review.id))
            .where(condition)
            .group_by(Review.rating)
        )
        dist = {str(star): 0 for star in range(1, 6)}
        for star, n in r.all():
            if str(star) in dist:
                dist[str(star)] = int(n)
        count = sum(dist.values())
        total = sum(int(star) * n for star, n in dist.items())
        return {
            "avg": round(total / count, 1) if count else None,
            "count": count,
            "distribution": dist,
        }

    async def my_reviewable_deals(
        self, buyer_id: str, seller_id: Optional[str] = None,
        store_id: Optional[str] = None,
    ) -> list[dict]:
        """The caller's deals - optionally with one seller, or on one
        shop's products - each saying whether it has been reviewed yet.

        This is what decides whether a "Write a review" button is shown at
        all, and what the review screen offers to pick from. `store_id` is
        how a store page asks the same question about its own sales: a
        review of that shop has to name a product the shop sold, never
        another shop of the same owner.

        A deal that has already been reviewed stays in the answer even if
        it is later cancelled or refunded. Status decides whether a review
        may be written; it does not erase the review that exists. Dropping
        the row here made a buyer who had reviewed a now-refunded deal look
        like a stranger to the seller and shop, and the UI offered them an
        ineligible state instead of "already reviewed".

        After the deals, one entry per seller the buyer has had a
        conversation with and no deal (_conversation_entries). Asked about a
        shop, only its owner's, and only when that is the owner's one live
        store: a review without a deal is that shop's then, and on any other
        shop's page "Rate this store" would be a promise the review breaks.
        """
        deals = await self._reviewable_deals(buyer_id, seller_id, store_id)
        dealt_with = {d["seller_id"] for d in deals}
        if store_id:
            store = (await self.db.execute(
                select(Store.owner_id).where(Store.id == store_id, Store.deleted_at.is_(None))
            )).first()
            if store is None or store.owner_id == buyer_id \
                    or await self._sole_store_of(store.owner_id) != store_id:
                return deals
            chats = await self._conversation_entries(
                buyer_id, seller_id=store.owner_id, dealt_with=dealt_with)
        else:
            chats = await self._conversation_entries(
                buyer_id, seller_id=seller_id, dealt_with=dealt_with)
        return deals + chats

    async def _reviewable_deals(
        self, buyer_id: str, seller_id: Optional[str], store_id: Optional[str],
    ) -> list[dict]:
        """my_reviewable_deals' deals, without the conversations."""
        reviewed_deal = exists(select(Review.id).where(
            Review.deal_id == Deal.id,
            Review.reviewer_id == buyer_id,
        ))
        q = select(Deal.id, Deal.seller_id, Deal.listing_id, Deal.agreed_price,
                   Deal.status, Deal.created_at, Deal.released_at).where(
            Deal.buyer_id == buyer_id,
            Deal.seller_id != buyer_id,
            or_(Deal.status.in_(REVIEWABLE_STATUSES), reviewed_deal),
        )
        if seller_id:
            q = q.where(Deal.seller_id == seller_id)
        if store_id:
            # A shop page may offer only a sale genuinely made through it:
            # the listing, the store and the deal must all name the same
            # seller. Filtering on Listing.store_id alone offered a review of
            # a person's sale on another owner's shop when the data was bad.
            q = q.where(exists(
                select(Listing.id)
                .join(Store, Store.id == Listing.store_id)
                .where(
                    Listing.id == Deal.listing_id,
                    Listing.store_id == store_id,
                    Listing.seller_id == Deal.seller_id,
                    Store.owner_id == Deal.seller_id,
                )
            ))
        deals = (await self.db.execute(q.order_by(Deal.created_at.desc()).limit(100))).all()
        if not deals:
            return []

        deal_ids = [d.id for d in deals]
        rv = await self.db.execute(
            select(Review.deal_id).where(
                Review.reviewer_id == buyer_id, Review.deal_id.in_(deal_ids)))
        reviewed = {row[0] for row in rv.all()}

        sr = await self.db.execute(
            select(User.id, User.name, User.nickname)
            .where(User.id.in_({d.seller_id for d in deals})))
        sellers = {uid: nickname or name for uid, name, nickname in sr.all()}
        # The product and the shop behind it, in one query: a store page's
        # "Rate this store" needs to know both, and the card shows the
        # product's name.
        lr = await self.db.execute(
            select(Listing.id, Listing.name, Listing.store_id, Listing.seller_id)
            .where(Listing.id.in_({d.listing_id for d in deals if d.listing_id})))
        listings = {lid: (name, store, seller) for lid, name, store, seller in lr.all()}
        shops = {}
        shop_ids = {store for _, store, _ in listings.values() if store}
        if shop_ids:
            shops = {sid: (name, owner) for sid, name, owner in (await self.db.execute(
                select(Store.id, Store.name, Store.owner_id)
                .where(Store.id.in_(shop_ids)))).all()}

        # Only include a shop when every link in deal -> listing -> store says
        # the same seller. A corrupt row still appears as a reviewable sale of
        # the person the buyer actually dealt with; it just cannot name an
        # unrelated shop or offer itself on that shop's page.
        metadata = {}
        for deal in deals:
            row = listings.get(deal.listing_id)
            listing_name = row[0] if row else None
            shop_id = shop_name = None
            if row and row[2] == deal.seller_id:
                shop = shops.get(row[1])
                if shop and shop[1] == deal.seller_id:
                    shop_id, shop_name = row[1], shop[0]
            metadata[deal.id] = (listing_name, shop_id, shop_name)

        return [{
            "deal_id": d.id,
            "seller_id": d.seller_id,
            "seller_name": sellers.get(d.seller_id) or "Seller",
            "listing_name": metadata[d.id][0] or "Listing",
            "store_id": metadata[d.id][1],
            "store_name": metadata[d.id][2],
            "agreed_price": d.agreed_price,
            "status": d.status.value if hasattr(d.status, "value") else d.status,
            "created_at": d.created_at.isoformat() if d.created_at else None,
            "completed_at": d.released_at.isoformat() if d.released_at else None,
            "already_reviewed": d.id in reviewed,
        } for d in deals]

    async def _update_seller_rating(self, seller_id: str) -> None:
        # with_for_update serialises concurrent cache refreshes on PostgreSQL;
        # SQLite ignores the hint and serialises the writer itself. The review
        # has already committed, so each refresh sees every committed row.
        seller = (await self.db.execute(
            select(User).where(User.id == seller_id).with_for_update()
            .execution_options(populate_existing=True)
        )).scalar_one_or_none()
        if seller is None:
            return
        r = await self.db.execute(
            select(func.avg(Review.rating)).where(Review.seller_id == seller_id)
        )
        avg = r.scalar()
        # No reviews is no average. This column is only a cache now - every
        # public surface reads reviews/stats.py - but writing 5.0 into it
        # would recreate the "unreviewed seller looks perfect" bug for any
        # legacy reader.
        # Also clear a stale cache when no reviews remain. There is no
        # delete-review route today, but moderation can remove a row;
        # leaving the old average behind would publish a score with no
        # records under it.
        seller.rating = round(float(avg), 2) if avg is not None else None
        await self.db.commit()

    @staticmethod
    def _public_name(name: Optional[str]) -> str:
        """First name and an initial - "Amina W." - the way the review cards
        name a buyer. Reviews are public; a buyer's full name is not."""
        parts = (name or "").split()
        if not parts:
            return "BROKA buyer"
        return f"{parts[0]} {parts[1][0]}." if len(parts) > 1 else parts[0]

    @staticmethod
    def _review_dict(r: Review) -> dict:
        """A review as the public reads it: the words, the stars and when -
        never the deal, reviewer or seller id. Those are for the audit row
        and the event, both of which stay inside BROKA."""
        return {
            "id": r.id,
            "rating": r.rating,
            "comment": r.comment,
            "created_at": r.created_at.isoformat() if r.created_at else None,
        }
