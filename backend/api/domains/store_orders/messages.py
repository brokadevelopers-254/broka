"""The words of every store-order notification, and who receives each one.

Pure, so the wording is tested once and both the in-app feed and the push
say the same thing. Each event names its recipients, and whether it is
worth a push or only a line in the order's updates: a store starting to
prepare is good to know when the buyer looks, not worth buzzing a phone.

Payment wording follows lifecycle.py: a report is what a person said,
never what BROKA saw.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Optional

from . import lifecycle as lc
from .pricing import format_minor

# Event kinds (store_order_events.kind). The notifications below key on them.
SUBMITTED = "submitted"
SELLER_ACCEPTED = "seller_accepted"
SELLER_PROPOSED_CHANGES = "seller_proposed_changes"
SELLER_DECLINED = "seller_declined"
BUYER_CONFIRMED = "buyer_confirmed"
BUYER_REJECTED_PROPOSAL = "buyer_rejected_proposal"
BUYER_CANCELLED = "buyer_cancelled"
SELLER_CANCELLED = "seller_cancelled"
PREPARING = "preparing"
READY_FOR_PICKUP = "ready_for_pickup"
DISPATCHED = "dispatched"
DELIVERED = "delivered"
COMPLETED = "completed"
PROBLEM_REPORTED = "problem_reported"
EXPIRED = "expired"
PAYMENT_ARRANGEMENT_SELECTED = "payment_arrangement_selected"
PAYMENT_REPORTED = "payment_reported"
# Payment-initiation deadline lifecycle (independent_escrow only):
PAYMENT_DEADLINE_PASSED = "payment_deadline_passed"
PAYMENT_EXTENDED = "payment_extended"
PAYMENT_EXTENSION_REQUESTED = "payment_extension_requested"

# What each event is called in an order's history.
EVENT_LABELS = {
    SUBMITTED: "Order request sent",
    SELLER_ACCEPTED: "Store accepted the order",
    SELLER_PROPOSED_CHANGES: "Store proposed changes",
    SELLER_DECLINED: "Store declined the order",
    BUYER_CONFIRMED: "Buyer confirmed the order",
    BUYER_REJECTED_PROPOSAL: "Buyer rejected the changes",
    BUYER_CANCELLED: "Buyer cancelled the order",
    SELLER_CANCELLED: "Store cancelled the order",
    PREPARING: "Store started preparing",
    READY_FOR_PICKUP: "Ready for collection",
    DISPATCHED: "Dispatched",
    DELIVERED: "Store reported it delivered",
    COMPLETED: "Buyer confirmed receipt",
    PROBLEM_REPORTED: "Buyer reported a problem",
    EXPIRED: "Order expired",
    PAYMENT_ARRANGEMENT_SELECTED: "Payment arrangement chosen",
    PAYMENT_REPORTED: "Payment reported",
    PAYMENT_DEADLINE_PASSED: "Escrow payment window passed - grace period started",
    PAYMENT_EXTENDED: "Store extended the escrow payment deadline",
    PAYMENT_EXTENSION_REQUESTED: "Buyer asked for more payment time",
}


@dataclass(frozen=True)
class Note:
    recipient_role: str
    title: str
    body: str
    push: bool


# ── The order's steps inside its conversation (service.conversation_timeline) ─
# The buyer's store conversation shows where each of their orders with the
# store went, between the messages: what was agreed and what happened, in
# each side's own words. Payment choices and reports stay on the order page:
# they are reports, worded with their warnings there.
TIMELINE_LABELS = {
    # kind: (the buyer reads, the store reads)
    SUBMITTED: ("You sent an order request", "New order request"),
    SELLER_ACCEPTED: ("The store accepted your order", "You accepted the order"),
    SELLER_PROPOSED_CHANGES: ("The store proposed changes", "You proposed changes"),
    SELLER_DECLINED: ("The store declined your order", "You declined the order"),
    BUYER_CONFIRMED: ("You confirmed the order", "The buyer confirmed the order"),
    BUYER_REJECTED_PROPOSAL: ("You turned the changes down", "The buyer turned your changes down"),
    BUYER_CANCELLED: ("You cancelled the order", "The buyer cancelled the order"),
    SELLER_CANCELLED: ("The store cancelled your order", "You cancelled the order"),
    PREPARING: ("The store started preparing it", "You started preparing it"),
    READY_FOR_PICKUP: ("Ready for collection", "Ready for collection"),
    DISPATCHED: ("On the way", "Dispatched"),
    DELIVERED: ("The store reports it delivered", "You reported it delivered"),
    COMPLETED: ("You confirmed you received it", "The buyer confirmed receipt - completed"),
    PROBLEM_REPORTED: ("You reported a problem", "The buyer reported a problem"),
    EXPIRED: ("The order request expired", "The order request expired"),
}


def timeline_label(kind: str, viewer_role: str) -> Optional[str]:
    words = TIMELINE_LABELS.get(kind)
    if words is None:
        return None
    return words[1] if viewer_role == lc.SELLER else words[0]


# ── Texts (api/core/notification_outbox.py) ────────────────────────────────
# Which updates are worth a text, to whom, and how long after the update
# the text waits. A store's text is an escalation: the push goes at once and
# the text only if the order is still where the update left it after
# ORDER_SELLER_SMS_DELAY_SECONDS - an answer from the app or the website in
# the meantime cancels it. A buyer's text waits ORDER_BUYER_SMS_DELAY_SECONDS,
# so a buyer watching the order page is not texted what they just saw.
# Starting to prepare, payment reports and the store's view of its own
# expiries are not worth a text: they are in the order's updates.

@dataclass(frozen=True)
class SmsRule:
    recipient_role: str
    # "seller" or "buyer": which delay applies.
    wait: str
    # Whether the order must still be in the status (and offer revision) the
    # update left it in when the text goes. A problem report changes no
    # status, so there is nothing to check.
    guard: bool = True
    # Whether opening the order since (its update marked read, which the app
    # and the website both do) makes the text pointless. Not for a store's
    # escalations: a new order the store looked at and left still needs its
    # answer, and that is what the text is for.
    unless_seen: bool = True


SMS_RULES = {
    SUBMITTED: SmsRule(lc.SELLER, "seller", unless_seen=False),
    BUYER_REJECTED_PROPOSAL: SmsRule(lc.SELLER, "seller", unless_seen=False),
    BUYER_CONFIRMED: SmsRule(lc.SELLER, "seller", unless_seen=False),
    BUYER_CANCELLED: SmsRule(lc.SELLER, "seller"),
    PROBLEM_REPORTED: SmsRule(lc.SELLER, "seller", guard=False),
    SELLER_ACCEPTED: SmsRule(lc.BUYER, "buyer"),
    SELLER_PROPOSED_CHANGES: SmsRule(lc.BUYER, "buyer"),
    SELLER_DECLINED: SmsRule(lc.BUYER, "buyer"),
    SELLER_CANCELLED: SmsRule(lc.BUYER, "buyer"),
    READY_FOR_PICKUP: SmsRule(lc.BUYER, "buyer"),
    DISPATCHED: SmsRule(lc.BUYER, "buyer"),
    DELIVERED: SmsRule(lc.BUYER, "buyer"),
    EXPIRED: SmsRule(lc.BUYER, "buyer"),
}


def sms_rule(kind: str, recipient_role: str, *, from_status: Optional[str],
             detail: Optional[dict]) -> Optional[SmsRule]:
    """The text an update earns its recipient, or None."""
    rule = SMS_RULES.get(kind)
    if rule is None or rule.recipient_role != recipient_role:
        return None
    # A buyer withdrawing a request the store had not committed to is in the
    # updates; one cancelling an order the store may be packing is a text.
    if kind == BUYER_CANCELLED and from_status != lc.CONFIRMED:
        return None
    # The buyer hears that the store never answered. An offer the buyer let
    # lapse is their own doing, and in the updates.
    if kind == EXPIRED and (detail or {}).get("stage") not in ("seller_response", "buyer_payment"):
        return None
    return rule


SMS_PART = 160


def _shorten(name: str, limit: int) -> str:
    name = " ".join((name or "").split())
    return name if len(name) <= limit else name[:max(limit - 3, 1)].rstrip() + "..."


def fit_sms(build, store_name: str, first_name: Optional[str]) -> str:
    """The text in one 160-character part where that is possible: the
    greeting goes first, then the store's name is shortened - never the
    link or what to do. A long one goes as two parts rather than lose those."""
    first = (first_name or "").strip()
    for greet in ((f"Hi {first}, " if first else ""), ""):
        text = build(greet, store_name)
        if len(text) <= SMS_PART:
            return text
    over = len(build("", store_name)) - SMS_PART
    return build("", _shorten(store_name, max(12, len(store_name) - over)))


def sms_text(kind: str, recipient_role: str, *, first_name: Optional[str], store_name: str,
             reference: str, item_count: int, total_minor: Optional[int], link: str,
             detail: Optional[dict] = None, reason_code: Optional[str] = None) -> Optional[str]:
    detail = detail or {}
    reason_code = reason_code or detail.get("reason_code")
    """What the text says. Facts the person already has a right to - the
    store, the order reference, its count and total - and where to act. No
    reason, note or address a person typed: those stay on the order page,
    behind sign-in."""
    total = format_minor(total_minor) if total_minor is not None else ""
    what = f" ({total})" if total else ""

    def say(sentence):
        # Signed as Zeno, as every text BROKA sends is (listings/sold_out.py).
        return lambda greet, store: f"{greet}Zeno from BROKA: {sentence(store)} {link}"

    if recipient_role == lc.SELLER:
        builds = {
            SUBMITTED: lambda s: f"new order {reference} for {s}{what} is waiting. Accept or decline:",
            BUYER_REJECTED_PROPOSAL: lambda s: f"the buyer turned down your changes to order {reference} for {s}. Answer it:",
            BUYER_CONFIRMED: lambda s: f"the buyer confirmed order {reference} for {s}{what}. Prepare it:",
            BUYER_CANCELLED: lambda s: f"the buyer cancelled confirmed order {reference} for {s}. Details:",
            PROBLEM_REPORTED: lambda s: f"the buyer reported a problem with order {reference} for {s}. See it:",
        }
    else:
        def _accepted(s):
            if detail.get("instant"):
                return f"{s} accepted order {reference}{what}. Pay now to keep it reserved:"
            return f"{s} accepted order {reference}{what}. Confirm it to go ahead:"

        def _declined(s):
            if reason_code == "out_of_stock":
                return f"{s} says the item is no longer available ({reference})."
            if reason_code == "delivery_unavailable":
                return f"{s} can't deliver to that area (order {reference})."
            return f"{s} declined order {reference}. Details:"

        def _expired(s):
            if detail.get("stage") == "buyer_payment":
                return f"payment time ran out for order {reference}, so {s}'s reservation ended. Rebook:"
            return f"{s} didn't answer order {reference} in time, so the request expired. Details:"

        builds = {
            SELLER_ACCEPTED: _accepted,
            SELLER_PROPOSED_CHANGES: lambda s: f"{s} proposed changes to order {reference}. Review them:",
            SELLER_DECLINED: _declined,
            SELLER_CANCELLED: lambda s: f"{s} cancelled order {reference}. Details:",
            READY_FOR_PICKUP: lambda s: f"order {reference} from {s} is ready for collection. Details:",
            DISPATCHED: lambda s: f"order {reference} from {s} is on its way. Details:",
            # The store's word, not the buyer's: only the buyer completes it.
            DELIVERED: lambda s: f"{s} reports order {reference} delivered. Got it? Confirm or report a problem:",
            EXPIRED: _expired,
        }
    sentence = builds.get(kind)
    if sentence is None:
        return None
    return fit_sms(say(sentence), store_name or "the store", first_name)


def web_push_note(kind: str, recipient_role: str, *, reference: str,
                  store_name: str, detail: Optional[dict] = None,
                  reason_code: Optional[str] = None) -> tuple[str, str]:
    detail = detail or {}
    reason_code = reason_code or detail.get("reason_code")
    """A browser notification's title and body. A browser notification shows
    on a lock screen and on a shared computer, so it carries less than the
    in-app feed: no buyer's name, no amount, no reason or note anyone typed,
    nothing about payment beyond that a report was made."""
    store = store_name or "The store"
    if recipient_role == lc.SELLER:
        notes = {
            SUBMITTED: ("New order request", f"Order {reference} for {store} is waiting for your answer."),
            BUYER_CONFIRMED: (f"Order {reference} confirmed", "The buyer confirmed. You can start preparing it."),
            BUYER_REJECTED_PROPOSAL: (f"Changes rejected on {reference}",
                                      "The buyer didn't accept your changes. The request is back with you."),
            BUYER_CANCELLED: (f"Order {reference} cancelled", "The buyer cancelled the order."),
            COMPLETED: (f"Order {reference} completed", "The buyer confirmed they received it."),
            PROBLEM_REPORTED: (f"Problem reported on {reference}",
                               "The buyer reported a problem. Open the order to see it."),
            PAYMENT_REPORTED: (f"Payment update on {reference}",
                               "Reported by the buyer. BROKA does not see or verify payments."),
            PAYMENT_DEADLINE_PASSED: (
                f"Order {reference} payment window passed",
                f"Stock is still reserved for a grace period. Extend the deadline or message the buyer.",
            ),
            PAYMENT_EXTENDED: (f"Payment window extended on {reference}", "You granted the buyer more time to pay."),
            PAYMENT_EXTENSION_REQUESTED: (f"More payment time requested on {reference}",
                                          "The buyer asked for more time to start the escrow payment."),
        }
    else:
        notes = {
            SELLER_ACCEPTED: ((f"{store} accepted your request", f"Order {reference}: stock is reserved. Pay now to go ahead.")
                              if detail.get("instant") else
                              (f"{store} accepted your order", f"Order {reference}: confirm the final details to go ahead.")),
            SELLER_PROPOSED_CHANGES: (f"{store} proposed changes", f"Order {reference}: review the new details."),
            SELLER_DECLINED: ((f"{store} - item unavailable", f"{store} says the item you asked for is no longer available.")
                              if reason_code == "out_of_stock" else
                              (f"{store} - delivery not possible", f"{store} can't deliver to that area right now.")
                              if reason_code == "delivery_unavailable" else
                              (f"{store} declined your order", f"Order {reference}. Open it for the details.")),
            SELLER_CANCELLED: (f"{store} cancelled your order", f"Order {reference}. Open it for the details."),
            READY_FOR_PICKUP: ("Your order is ready for collection", f"Order {reference} from {store}."),
            DISPATCHED: ("Your order is on its way", f"Order {reference} from {store}."),
            DELIVERED: (f"{store} reports your order delivered",
                        f"Order {reference}: confirm you received it, or report a problem."),
            EXPIRED: ("Your order request expired", f"Order {reference} with {store} has expired."),
            PAYMENT_REPORTED: (f"{store}: payment update", f"Order {reference}. BROKA does not see or verify payments."),
            PAYMENT_DEADLINE_PASSED: (
                f"Payment window passed on {reference}",
                f"Order {reference} is still reserved during the grace period. You can still start escrow or ask {store} for time.",
            ),
            PAYMENT_EXTENDED: (f"{store} gave you more payment time",
                               f"Your payment window for order {reference} was extended. Open it to pay."),
        }
    return notes.get(kind, (f"Update on order {reference}", f"{store}. Open the order to see it."))


def _items(n: int) -> str:
    return f"{n} item{'s' if n != 1 else ''}"


def _first_name(name: Optional[str]) -> str:
    first = (name or "").strip().split(" ")[0]
    return first or "A buyer"


def notes_for(
    kind: str,
    *,
    reference: str,
    store_name: str,
    buyer_name: Optional[str],
    item_count: int,
    total_minor: Optional[int],
    detail: Optional[dict] = None,
) -> list[Note]:
    """Who hears about `kind`, and what they are told."""
    detail = detail or {}
    total = format_minor(total_minor) if total_minor is not None else ""
    buyer = _first_name(buyer_name)
    if kind == SUBMITTED:
        return [Note(lc.SELLER, "New order request",
                     f"{buyer} wants {_items(item_count)} ({total}). Check availability and reply.", True)]
    if kind == SELLER_ACCEPTED:
        if detail.get("instant"):
            return [Note(lc.BUYER, f"{store_name} accepted your request",
                         f"Order {reference}: {total}. Stock reserved for you - pay now to go ahead.", True)]
        return [Note(lc.BUYER, f"{store_name} accepted your order",
                     f"Order {reference}: {total}. Confirm the final details to go ahead.", True)]
    if kind == SELLER_PROPOSED_CHANGES:
        return [Note(lc.BUYER, f"{store_name} proposed changes",
                     f"Order {reference}: review the new details ({total}) and confirm or reject them.", True)]
    if kind == SELLER_DECLINED:
        reason = detail.get("reason")
        return [Note(lc.BUYER, f"{store_name} declined your order",
                     f"Order {reference}" + (f": {reason}" if reason else "."), True)]
    if kind == BUYER_CONFIRMED:
        return [Note(lc.SELLER, f"Order {reference} confirmed",
                     f"{buyer} confirmed {total}. You can start preparing it.", True)]
    if kind == BUYER_REJECTED_PROPOSAL:
        return [Note(lc.SELLER, f"Changes rejected on {reference}",
                     f"{buyer} didn't accept your changes. The request is back with you.", True)]
    if kind == BUYER_CANCELLED:
        return [Note(lc.SELLER, f"Order {reference} cancelled", f"{buyer} cancelled the order.", True)]
    if kind == SELLER_CANCELLED:
        reason = detail.get("reason")
        return [Note(lc.BUYER, f"{store_name} cancelled your order",
                     f"Order {reference}" + (f": {reason}" if reason else "."), True)]
    if kind == PREPARING:
        return [Note(lc.BUYER, f"{store_name} is preparing your order", f"Order {reference}.", False)]
    if kind == READY_FOR_PICKUP:
        return [Note(lc.BUYER, "Your order is ready for collection",
                     f"Order {reference} from {store_name}.", True)]
    if kind == DISPATCHED:
        return [Note(lc.BUYER, "Your order is on its way", f"Order {reference} from {store_name}.", True)]
    if kind == DELIVERED:
        return [Note(lc.BUYER, f"{store_name} reports your order delivered",
                     f"Order {reference}: confirm you received it, or report a problem.", True)]
    if kind == COMPLETED:
        return [Note(lc.SELLER, f"Order {reference} completed",
                     f"{buyer} confirmed they received it.", True)]
    if kind == PROBLEM_REPORTED:
        return [Note(lc.SELLER, f"Problem reported on {reference}",
                     f"{buyer} reported a problem with this order. Open it to see what they said.", True)]
    if kind == EXPIRED:
        stage = detail.get("stage")
        buyer_body = (f"{store_name} didn't reply in time to order {reference}."
                      if stage == "seller_response" else
                      (f"Order {reference} was not paid or extended by the end of the grace period, so {store_name}'s stock reservation ended."
                       if stage == "buyer_payment" else
                       f"Order {reference} wasn't confirmed in time, so the store's offer lapsed."))
        return [
            Note(lc.BUYER, "Your order request expired", buyer_body, True),
            Note(lc.SELLER, f"Order {reference} expired",
                 "No reply came in time." if stage == "seller_response"
                 else "The buyer didn't confirm in time; reserved stock is available again.", False),
        ]
    if kind == PAYMENT_ARRANGEMENT_SELECTED:
        label = lc.ARRANGEMENT_LABELS.get(detail.get("arrangement") or "", "a payment arrangement")
        provider = detail.get("provider_name")
        return [Note(lc.SELLER, f"Payment arrangement on {reference}",
                     f"{buyer} chose: {label}" + (f" ({provider})." if provider else "."), False)]
    if kind == PAYMENT_REPORTED:
        spec = lc.REPORT_KINDS.get(detail.get("report_kind") or "")
        if spec is None:
            return []
        if spec.role == lc.BUYER:
            return [Note(lc.SELLER, f"{spec.label} on {reference}",
                         "Reported by the buyer. BROKA does not see or verify payments - "
                         "check your own records before you hand anything over.", True)]
        return [Note(lc.BUYER, f"{store_name}: {spec.label.lower()}",
                     f"Order {reference}. Reported by the store; BROKA does not see or verify payments.", True)]
    if kind == PAYMENT_DEADLINE_PASSED:
        # The initial escrow window passed but the order was NOT cancelled:
        # stock stays held through the resolution window so both sides can
        # talk, extend (seller) or start/report escrow.
        until = detail.get("resolution_until_label") or "the grace period"
        return [
            Note(lc.BUYER, f"Payment window passed on {reference}",
                 f"Stock is still reserved until {until}. Start escrow, or ask {store_name} to extend your deadline.", True),
            Note(lc.SELLER, f"Order {reference} payment window passed",
                 f"The buyer hasn't started escrow yet. Stock stays held until {until} - you can extend the deadline from the card.", True),
        ]
    if kind == PAYMENT_EXTENDED:
        prev_label = detail.get("previous_deadline_label") or "the previous deadline"
        new_label = detail.get("deadline_label") or "a new time"
        count = int(detail.get("extension_count") or 1)
        return [
            Note(lc.BUYER, f"{store_name} extended your payment deadline",
                 f"Order {reference}: payment window moved from {prev_label} to {new_label} "
                 f"(extension {count}). The countdown continues.", True),
            Note(lc.SELLER, f"Payment deadline extended on {reference}",
                 f"Order {reference}: payment deadline extended to {new_label} (extension {count}).", False),
        ]
    if kind == PAYMENT_EXTENSION_REQUESTED:
        return [Note(lc.SELLER, f"{buyer} asked for more payment time on {reference}",
                     f"Order {reference}: the buyer asked for more time to start escrow. "
                     "Open the card to grant an extension or reply in chat.", True)]
    return []
