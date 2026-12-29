"""One turn of Zeno as the user's assistant - text or voice, it is the same
turn.

    message -> ESCROW WALKTHROUGH (one step at a time, no model) when the
               message starts one or answers one (escrow_walkthrough.py)
            -> SCAM GUIDANCE (no model) when the message describes a known
               scam pattern - a deposit to reserve, an OTP request, a
               screenshot as proof - or asks what to check before paying
               (fraud_guidance.py). Written answers: on this question
               "usually right" is not good enough.
            -> FAST PATH (plain commands and how-to guides, no model)
            -> or MODEL (talk, and propose at most one action), given the
               user's own data for the topics the question is about
               -> if it asks for data it wasn't given (NEED_INFO): fetch it
                  and ask once more - never more than two model calls
            -> GUARD: a model's reply that gives a phone, till or paybill
               number, an unapproved web address, a made-up fee or an
               unearned promise is replaced (fraud_guidance.guard_reply)
            -> CLEAN (closed vocabulary)  -> RESOLVE (whose conversation?)
            -> {reply, action}

What costs money here is model calls and prompt size, so: commands and
guides take none; data goes in only for the topics a question is about
(knowledge.topics_for); and the second call happens only when the model
asks for data the rules did not foresee.

The app does what the action says: opens a screen, runs a search, hands a
shopping request to the Buying Agent, opens a chat - and, for a CALL, puts
a confirmation in front of the user and only then goes through
POST /calls/initiate, the one path in BROKA that can ring a phone. This
module never rings, sends or changes anything; like every other Zeno
action (ZENO_ACTIONS.md), a misheard or talked-into proposal costs at most
a button the user doesn't press.

Stateless, like the Buying Agent: the app sends the transcript each turn.
"""
from __future__ import annotations

import logging
import re
from typing import Optional

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from api.database import Deal, DealStatus, User
from api.models.store import Store
from api.domains.ai_broker.service import AIBrokerService
from api.domains.escrow_directory import catalogue
from . import (contacts, conversation, escrow_walkthrough, fraud_guidance, guides, intents, knowledge,
               listing_context, visual_guides)

logger = logging.getLogger(__name__)

# How many people Zeno offers when "call Jane" fits more than one.
MAX_CHOICES = 4

_SCREEN_NAMES = {
    "home": ("Home", "Nyumbani"),
    "inbox": ("your inbox", "ujumbe wako"),
    "sell": ("Sell", "Uza"),
    "menu": ("the menu", "menyu"),
    "profile": ("your profile", "wasifu wako"),
    "settings": ("Settings", "mipangilio"),
    "search": ("Search", "utafutaji"),
    "buying_agent": ("the Buying Agent", "wakala wa ununuzi"),
    "seller_dashboard": ("your seller dashboard", "dashibodi yako ya muuzaji"),
    "deal_history": ("your deals", "mikataba yako"),
    "verify": ("verification", "uthibitisho"),
    "market_insights": ("market insights", "maarifa ya soko"),
    "how_broka_works": ("how BROKA works", "jinsi BROKA inavyofanya kazi"),
    "store_setup": ("store setup", "kufungua duka"),
    "my_store": ("your store", "duka lako"),
    "start_selling": ("Start selling", "anza kuuza"),
    "escrow_services": ("the escrow services", "huduma za escrow"),
}

# Under a model's reply while an escrow walkthrough is under way: the way
# back to the steps after a question. And under any reply about escrow
# that didn't start one.
_RESUME = ["Done - what's next?", "Repeat this step"]
_OFFER_WALKTHROUGH = ["Walk me through it step by step"]


def _sw(language: str) -> bool:
    return (language or "").lower() in ("swahili", "sheng")


def _confirmation(action: dict, language: str) -> str:
    """Zeno's line for a command it recognised without the model."""
    sw = _sw(language)
    kind = action["type"]
    if kind == "NAVIGATE":
        name = _SCREEN_NAMES.get(action["destination"], (action["destination"],) * 2)[1 if sw else 0]
        return f"Nafungua {name}." if sw else f"Opening {name}."
    if kind == "SEARCH":
        q = action["query"]
        return f"Natafuta \"{q}\"." if sw else f"Searching for \"{q}\"."
    if kind == "GUIDE":
        title = (action.get("guide_content") or {}).get("title", "")
        return f"{title} - hatua hizi hapa." if sw else f"{title} - here's how."
    if kind == "FIND_FOR_ME":
        return ("Nimempa Wakala wa Ununuzi - atakuuliza machache kisha atafute."
                if sw else "Handing that to the Buying Agent - it'll ask a question or two, then go looking.")
    target = action.get("target") or {}
    who = (target.get("peer_name") or "").split(" ")[0] or action.get("contact", "")
    if kind == "CALL":
        video = action.get("call_type") == "video"
        if sw:
            return f"Nampigia {who} simu ya {'video' if video else 'sauti'} - thibitisha tu."
        return f"{'Video calling' if video else 'Calling'} {who} - just confirm."
    return f"Nafungua mazungumzo yako na {who}." if sw else f"Opening your chat with {who}."


def _no_match(action: dict, language: str) -> str:
    who = action.get("contact", "")
    if _sw(language):
        return (f"Sijampata \"{who}\" kwenye mazungumzo yako. Naweza kupiga au kufungua "
                "mazungumzo na watu unaoongea nao kwenye BROKA tu.")
    return (f"I couldn't find \"{who}\" in your conversations. I can only call or open chats "
            "with people you're already talking to on BROKA.")


def _choose(choices: list[dict], language: str) -> str:
    names = [f"{c['peer_name']} ({c['listing_name']})" if c.get("listing_name") else c["peer_name"]
             for c in choices]
    word = "au" if _sw(language) else "or"
    listed = names[0] if len(names) == 1 else ", ".join(names[:-1]) + f" {word} {names[-1]}"
    return f"Yupi - {listed}?" if _sw(language) else f"Which one - {listed}?"


def _offer(action: dict, language: str) -> str:
    """Zeno's line for a search it offers, about a listing, and waits on."""
    q = action["query"]
    if _sw(language):
        return f"Nikutafutie \"{q}\" badala yake?"
    return f"Want me to look for \"{q}\" instead?"


def _gone(language: str) -> str:
    """Asked from a listing buyers can no longer see. The model used to be
    asked anyway, with no listing to read - "is this a fair price?" about
    nothing."""
    if _sw(language):
        return ("Siwezi kufungua tangazo hilo tena - huenda limeondolewa au halipo BROKA kwa sasa. "
                "Niambie unachotafuta nikusaidie kupata kingine.")
    return ("I can't open that listing any more - it may have been removed, or it's off BROKA "
            "for now. Tell me what you're after and I'll help you find another.")


def _finding_similar(action: dict, language: str) -> str:
    """Zeno's line for "find me something similar", handed to the Buying Agent."""
    title = ((action.get("slots") or {}).get("query") or "").strip()
    if _sw(language):
        return f"Natafuta bidhaa kama \"{title}\" - Wakala wa Ununuzi anaanza sasa."
    return f"Looking for listings like \"{title}\" - the Buying Agent is on it."


# The user talking about themselves - "my rating", "show me my sales".
# Asked from someone else's listing, anything else about trust, reviews
# or sales is about the seller.
_ABOUT_THEMSELF = re.compile(r"\b(?:my|mine|myself|yangu|wangu|changu|zangu|langu)\b", re.IGNORECASE)


def is_free_turn(message: str, history: list[dict], image_base64: Optional[str] = None) -> bool:
    """A turn that is never one of the day's Zeno sessions: a step of the
    escrow walkthrough, or a written answer about a scam pattern - neither
    is answered by a model (escrow_walkthrough.py, fraud_guidance.py).
    Paying safely, and being warned off a scam, are not things to ration: a
    free account that had used its day's sessions must still be told that
    "send a deposit to reserve it" is a scam."""
    if image_base64:
        return False
    text = intents.normalise(message)
    return (escrow_walkthrough.turn(text, history) is not None
            or fraud_guidance.reply_for(text) is not None)


async def listing_access(db: AsyncSession, user_id: str, listing_id: str) -> str:
    """listing_context.OWN, VISIBLE or GONE - for the router, which counts
    a session only for questions about someone else's listing."""
    return await listing_context.access(db, user_id, listing_id)


async def _aim_at_listing(db: AsyncSession, user_id: str, listing_id: str, action: dict) -> dict:
    """A search asked for from a listing, aimed at it.

    "Find me something similar" reached the Buying Agent as the query
    "something similar": no category, no item, and it asked "what is it
    you're looking for?" - and the listing itself could come back as a
    result. A query that only means "like this one" becomes the listing's
    title, with its category and subcategory; any FIND_FOR_ME from here
    also carries the listing's id, so the Buying Agent leaves it out of its
    results and the hunt is part of this listing's session
    (premium/zeno_sessions.py). A query with words of its own keeps them,
    and no category: "a laptop" asked from a phone's listing is not a
    phone.
    """
    if action.get("type") not in ("SEARCH", "FIND_FOR_ME"):
        return action
    similar = await listing_context.similar_to(db, user_id, listing_id)
    if similar is None:
        return action
    out = dict(action)
    reference = intents.refers_to_listing(action.get("query") or "")
    if action["type"] == "SEARCH":
        if reference and similar["slots"].get("query"):
            out["query"] = similar["slots"]["query"][:intents.MAX_QUERY_CHARS]
        return out
    if reference:
        out["query"] = f"Something like {similar['title']}"[:intents.MAX_QUERY_CHARS]
        out["slots"] = dict(similar["slots"])
    out["from_listing_id"] = similar["listing_id"]
    return out


def _offline(language: str) -> str:
    """The whole of what Zeno says when no model answers: that it failed.

    It used to advertise what still worked ("open my inbox"), which read
    like an answer and left the failure unsaid - the user had asked a
    question and got suggestions for other ones. Say it plainly, and ask
    them to try again.
    """
    if _sw(language):
        return "Samahani, hilo halikufanikiwa. Tafadhali jaribu tena."
    return "Sorry, that wasn't successful. Please try again."


async def _first_name(db: AsyncSession, user_id: str) -> str:
    name = (await db.execute(select(User.name).where(User.id == user_id))).scalar_one_or_none()
    return (name or "").strip()


def _guarded(reply: str, records: list[dict], message: str, has_image: bool,
             *, allowed_demo_amounts: frozenset[str] = frozenset(),
             payment_reference: bool = False) -> tuple[str, list[str]]:
    """A model's [reply], made safe to show: refused if it breaks the rules
    in fraud_guidance.guard_reply, and followed by the payment-screenshot
    caution when the user sent a photo that is probably a payment (a model
    can read what a screenshot says, not whether it is true)."""
    safe, problems = fraud_guidance.guard_reply(
        reply, records, allowed_demo_amounts=allowed_demo_amounts,
        payment_reference=payment_reference,
    )
    if problems:
        logger.warning("[zeno_assistant] reply replaced by the fraud guard: %s", ",".join(problems))
    caution = fraud_guidance.image_caution(message, has_image)
    if caution and caution not in safe:
        safe = f"{safe}\n\n{caution}"
    return safe, problems


def _scam_turn(found: dict) -> dict:
    """A written scam-guidance answer, in the shape of every other turn."""
    return {"reply": found["reply"], "action": None, "source": "rules",
            "suggestions": found.get("suggestions", []), "guidance": found["id"]}


def _walkthrough_turn(walk: dict) -> dict:
    out = {"reply": walk["reply"], "action": None, "source": "rules",
           "suggestions": walk.get("suggestions", [])}
    if walk.get("link"):
        out["link"] = walk["link"]
    return out


def _guard_visual_reply(manifest: dict, out: dict, message: str, records: list[dict]) -> tuple[str, list[str]]:
    """Applies the fraud guard with the same screenshot-only amount rules on
    both the signed-in AI visual turn and the model-free guest visual turn."""
    # The KSh 2,500 / 2,681 (and arithmetic difference 181) demo figures belong
    # strictly to the payment-reference context, never to general chat or the
    # homepage/details stages. payment_reference also turns on the fee-structure
    # attribution guard so a published band cannot be passed off as what the
    # screenshot proves.
    payment_reference = bool(out.get("payment_reference")) and (
        out["visual_guide"]["stage"] == "payment_details"
    )
    stage_demo = manifest.get("stage_demo_amounts", {})
    demo_amounts = stage_demo.get("payment_details", frozenset()) if payment_reference else (
        stage_demo.get(out["visual_guide"]["stage"], frozenset())
        if out["visual_guide"]["stage"] != "payment_details" else frozenset()
    )
    reply, blocked = _guarded(
        out["reply"], records, message, False,
        allowed_demo_amounts=demo_amounts, payment_reference=payment_reference,
    )
    if blocked and "unsupported_fee_explanation" in blocked:
        # Never leave the user with only a generic refusal when the safe
        # manifest payment explanation is available and verified.
        pay_asset = next(a for a in manifest["assets"] if a["id"] == "ke_payment_details")
        header = out["reply"].split("\n\n", 1)[0]
        reply = f"{header}\n\n{pay_asset['fallback_explanation']}"
    return reply, blocked


async def escrow_guide_turn(db: AsyncSession, message: str, history: list[dict],
                            guide_context: Optional[dict] = None) -> dict:
    """One turn of the escrow guide for someone who need not be signed
    in: the web storefront's "Let Zeno guide me" (POST /zeno/escrow-guide/turn).

    Without a visual guide_context it is the app's walkthrough and its written
    answers to known scams, word for word - and nothing else. With a visual
    guide_context (or an active visual-guide session in history) it reuses the
    provider visual guide engine with model_service=None: the verified
    manifest supplies the reference screenshot, checkpoints and reply, so a
    guest gets the visual card without spending an unauthenticated model call.
    Other providers never get Kenya Escrow's manifest or illustrations. No
    turn on this route reads user data or proposes an action.
    """
    # The listed providers as of the last 30 seconds, as in assistant_turn.
    from api.domains.escrow_directory import repository as directory
    records = await catalogue.refresh(lambda: directory.load_stored(db))

    if visual_guides.should_handle(message, history, guide_context):
        if (visual_guides.has_deal(guide_context)
                or visual_guides.is_general_escrow_question(message)
                or visual_guides.is_intro_control(message, history, guide_context)):
            manifest = visual_guides.manifest_for(
                (guide_context or {}).get("provider_id") if isinstance(guide_context, dict) else None
            ) or visual_guides.manifest_for("kenya_escrow")
            if manifest is not None:
                out = await visual_guides.run_turn(
                    manifest,
                    message=message,
                    history=history,
                    voice=False,
                    guide_context=guide_context,
                    model_service=None,
                )
                reply, blocked = _guard_visual_reply(manifest, out, message, records)
                return {
                    "reply": reply,
                    "action": None,
                    "source": "rules",
                    "suggestions": out["suggestions"],
                    "visual_guide": out["visual_guide"],
                    **({"guarded": blocked} if blocked else {}),
                }
        # No deal in hand (the standalone Zeno screen): a guest has no deals
        # to be asked about, and must be told where guidance happens.
        return _guest_deal_gate()

    text = intents.normalise(message)
    walk = escrow_walkthrough.turn(text, history)
    if walk is not None:
        return _walkthrough_turn(walk)
    found = fraud_guidance.reply_for(text)
    if found is not None:
        return _scam_turn(found)
    return _walkthrough_turn(escrow_walkthrough.off_script(history))


async def _resolve(db: AsyncSession, user_id: str, action: dict) -> tuple[dict, Optional[str]]:
    """Fill in who a CALL / OPEN_CHAT is for, or build a GUIDE for this
    user. Returns the action and, when it cannot be done as asked, what
    Zeno should say instead."""
    if action["type"] == "GUIDE":
        built = await guides.build(db, user_id, action["guide"])
        if built is None:
            return {"type": "NONE"}, "no_guide"
        return {"type": "GUIDE", "guide": action["guide"], "guide_content": built}, None
    if action["type"] not in ("CALL", "OPEN_CHAT"):
        return action, None
    partners = await contacts.conversation_partners(db, user_id)
    found = contacts.resolve(partners, action["contact"])
    if not found:
        return {"type": "NONE"}, "no_match"
    if len(found) == 1:
        return {**action, "target": found[0].to_target(),
                "requires_confirmation": action["type"] == "CALL"}, None
    return {**action, "choices": [p.to_target() for p in found[:MAX_CHOICES]],
            "requires_confirmation": True}, "choose"


# Screenshot-only figures (the demo amounts and homepage stat totals) are
# allowed ONLY on that stage's visual-guide turn (manifest.stage_demo_amounts),
# never on general chat - and guard_reply's phone/URL/promise checks still run.


# ── The escrow visual guide needs a deal ───────────────────────────────────
# The provider's visual guide walks through ONE deal: its item, its amount,
# its side. In the deal's own room that deal is injected by the server
# (negotiate.py _room_visual_turn); from Stage 1 preparation the screen sends
# its deal context. From the standalone Zeno screen, with no deal in hand,
# Zeno only explains what escrow is / how it works - anything that asks to be
# guided through paying is asked which ongoing deal it means (app: the
# negotiation room; web storefront: the order) and continues in that deal's
# own Zeno room, where the visual guide has the deal in front of it.

_TERMINAL_DEALS = (DealStatus.released, DealStatus.refunded, DealStatus.cancelled)
_AFFIRMATIVE = re.compile(
    r"^(?:yes|yeah|yep|sure|ok(?:ay)?|that one|the first(?: one)?|ndio|sawa|correct|right)\s*[.!]*$", re.I)
_DEAL_QUESTION = re.compile(
    r"^(?:Is it your ongoing negotiation |Which ongoing negotiation do you mean\?|Ni mazungumzo (?:yako|yapi)\b)", re.I)
_ORDER_QUESTION = re.compile(r"^(?:Is it your order |Which order do you mean\? Is it your order )", re.I)


def _first_of(name: str) -> str:
    parts = (name or "").split()
    return parts[0] if parts else ""


def _deal_phrase(p: contacts.Partner, sw: bool = False) -> str:
    first = _first_of(p.peer_name) or ("wewe" if sw else "them")
    title = (p.listing_name or "").strip()
    if sw:
        return f"na {first}" + (f" kuhusu {title}" if title else "")
    if not title:
        return f"with {first}"
    if title.lower().startswith(("the ", "a ", "an ")):
        return f"with {first} concerning {title}"
    return f"with {first} concerning the {title}"


def _open_deal_turn(p: contacts.Partner, language: str) -> dict:
    """One deal confirmed: open its Zeno room, where the visual guide runs
    with that deal in front of it."""
    sw = _sw(language)
    first = _first_of(p.peer_name) or ("them" if not sw else "wewe")
    title = (p.listing_name or "").strip()
    if sw:
        reply = (f"Nafungua mazungumzo yako na {first}" + (f" kuhusu {title}" if title else "")
                 + ". Nitaendelea na mwongozo wa Kenya Escrow hapo.")
    else:
        reply = (f"Opening your chat with {first}" + (f" about {title}" if title else "")
                 + ". I'll continue the Kenya Escrow guide there.")
    return {
        "reply": reply,
        "action": {
            "type": "OPEN_CHAT",
            "target": p.to_target(),
            "requires_confirmation": False,
            "start_escrow_guide": True,
        },
        "source": "rules",
    }


def _deal_choices_turn(shown: list[contacts.Partner], language: str) -> dict:
    """Ask which ongoing negotiation it is, listing the ones there are."""
    sw = _sw(language)
    phrases = [_deal_phrase(p, sw) for p in shown]
    if len(phrases) == 1:
        reply = (f"Ni mazungumzo yako {phrases[0]}?" if sw
                 else f"Is it your ongoing negotiation {phrases[0]}?")
    else:
        joined = (", ".join(phrases[:-1]) + f", au {phrases[-1]}" if sw
                  else ", ".join(phrases[:-1]) + f", or {phrases[-1]}")
        reply = (f"Ni mazungumzo yapi? Ni yako {joined}?" if sw
                 else f"Which ongoing negotiation do you mean? Is it your negotiation {joined}?")
    return {
        "reply": reply,
        "action": {
            "type": "OPEN_CHAT",
            "choices": [p.to_target() for p in shown[:MAX_CHOICES]],
            "requires_confirmation": True,
            "start_escrow_guide": True,
            "choices_title": "Mkataba upi nikuongoze?" if sw else "Which deal should I guide you through?",
        },
        "source": "rules",
    }


def _no_ongoing_deal(language: str) -> dict:
    sw = _sw(language)
    if sw:
        return {
            "reply": ("Huna mazungumzo yanayoendelea sasa, kwa hivyo sina mkataba wa kukuongoza kuulipia. "
                      "Ukiongea na muuzaji au mnunuzi kuhusu bidhaa, gusa Escrow kwenye mazungumzo hayo "
                      "nami nitakuongoza hatua kwa hatua. Naweza pia kukueleza escrow ni nini."),
            "action": None,
            "suggestions": ["Escrow ni nini?", "Escrow inafanyaje kazi?"],
            "source": "rules",
        }
    return {
        "reply": ("You don't have an ongoing negotiation right now, so there's no deal for me to walk "
                  "through. When you're chatting with a buyer or seller about an item, tap Escrow in that "
                  "chat and I'll guide you through paying safely there. I can also explain what escrow is "
                  "and how it works."),
        "action": None,
        "suggestions": ["What is escrow?", "How does escrow work?"],
        "source": "rules",
    }


def _asked_about_deal(history: list[dict], partners: list[contacts.Partner]) -> list[contacts.Partner]:
    """The negotiation(s) Zeno's last question was about, when the user
    answers it with a plain "yes"."""
    last = ""
    for h in reversed((history or [])[-8:]):
        if h.get("role") != "user":
            last = str(h.get("content") or "")
            break
    text = last.strip()
    if not text or not _DEAL_QUESTION.match(text):
        return []
    low = text.lower()
    found = []
    for p in partners:
        first = _first_of(p.peer_name).lower()
        title = (p.listing_name or "").strip().lower()
        if first and first in low and (not title or title in low):
            found.append(p)
    return found


async def _ongoing_partners(db: AsyncSession, user_id: str) -> list[contacts.Partner]:
    """The user's negotiation threads, newest first, minus any whose deal is
    already finished (released, refunded, cancelled) - not something to
    guide anyone through."""
    partners = await contacts.conversation_partners(db, user_id)
    if not partners:
        return []
    top = partners[:12]
    rows = (await db.execute(
        select(Deal.listing_id, Deal.buyer_id, Deal.status).where(
            Deal.listing_id.in_({p.listing_id for p in top}),
            Deal.buyer_id.in_({p.buyer_id for p in top}),
        )
    )).all()
    finished = {(lid, bid) for lid, bid, st in rows if st in _TERMINAL_DEALS}
    return [p for p in partners if (p.listing_id, p.buyer_id) not in finished]


def _order_choice(o: dict, role: str) -> dict:
    """One open store order, as the web storefront's Zeno can show it: what
    it is for and where, never the buyer's address, phone or note."""
    item = (o.get("first_item") or "").strip()
    count = int(o.get("item_count") or 0)
    if item and count > 1:
        item = f"{item} +{count - 1} more"
    return {
        "order_id": o.get("id") or "",
        "reference": o.get("reference") or "",
        "item": item,
        "store_name": ((o.get("store") or {}).get("name") or "").strip(),
        "role": role,
        "status_label": o.get("status_label") or "",
        "_at": o.get("updated_at") or "",
    }


def _public_order(c: dict) -> dict:
    return {k: v for k, v in c.items() if not k.startswith("_")}


def _order_phrase(c: dict) -> str:
    item, store = c["item"], c["store_name"]
    if item and store:
        return f"for {item} from {store}"
    if item:
        return f"for {item}"
    if c["reference"]:
        return c["reference"]
    return "on BROKA"


async def _open_store_orders(db: AsyncSession, user_id: str) -> list[dict]:
    """The signed-in storefront visitor's open orders, as buyer and as store
    owner, most recently changed first. A store-order read that fails leaves
    the gate with the orders it could read - never a failed turn."""
    from api.domains.store_orders import service as orders
    rows: list[tuple[str, dict]] = []
    try:
        buyer = await orders.list_for_buyer(db, user_id, scope="open", limit=MAX_CHOICES)
        for o in buyer.get("items", []):
            c = _order_choice(o, "buyer")
            rows.append((c["_at"], c))
    except Exception:
        logger.warning("[zeno_assistant] open buyer orders unavailable", exc_info=True)
    try:
        stores = (await db.execute(
            select(Store).where(Store.owner_id == user_id, Store.deleted_at.is_(None))
        )).scalars().all()
        for store in stores:
            res = await orders.list_for_store(db, store, group="open", limit=MAX_CHOICES)
            for o in res.get("items", []):
                c = _order_choice(o, "seller")
                rows.append((c["_at"], c))
    except Exception:
        logger.warning("[zeno_assistant] open seller orders unavailable", exc_info=True)
    rows.sort(key=lambda r: r[0], reverse=True)
    return [c for _, c in rows[:MAX_CHOICES]]


def _order_named(c: dict, said: str) -> bool:
    if not said:
        return False
    if c["reference"] and c["reference"].lower() in said:
        return True
    item = c["item"].split(" +")[0].strip().lower()
    if item and item in said:
        return True
    store = c["store_name"].strip().lower()
    return bool(store and store in said)


def _orders_asked_about(history: list[dict], orders: list[dict]) -> list[dict]:
    last = ""
    for h in reversed((history or [])[-8:]):
        if h.get("role") != "user":
            last = str(h.get("content") or "")
            break
    text = last.strip()
    if not text or not _ORDER_QUESTION.match(text):
        return []
    low = text.lower()
    found = []
    for c in orders:
        item = c["item"].split(" +")[0].strip().lower()
        store = c["store_name"].strip().lower()
        if item and item in low and (not store or store in low):
            found.append(c)
    return found


def _open_order_turn(c: dict) -> dict:
    return {
        "reply": f"Opening your order {_order_phrase(c)}. I'll continue the Kenya Escrow guide there.",
        "action": {
            "type": "OPEN_ORDER",
            "requires_confirmation": False,
            "order_choices": [_public_order(c)],
        },
        "source": "rules",
    }


def _order_choices_turn(shown: list[dict]) -> dict:
    phrases = [_order_phrase(c) for c in shown]
    if len(phrases) == 1:
        reply = f"Is it your order {phrases[0]}?"
    else:
        joined = ", ".join(f"your order {p}" for p in phrases[:-1]) + f", or your order {phrases[-1]}"
        reply = f"Which order do you mean? Is it {joined}?"
    return {
        "reply": reply,
        "action": {
            "type": "OPEN_ORDER",
            "requires_confirmation": True,
            "order_choices": [_public_order(c) for c in shown[:MAX_CHOICES]],
        },
        "source": "rules",
    }


def _no_open_order() -> dict:
    return {
        "reply": ("I couldn't find an open order on your account. Step-by-step escrow guidance is for a "
                  "specific order - open the order you want help with, or start one from a store, and ask "
                  "me there. I can explain what escrow is and how it works right here."),
        "action": None,
        "suggestions": ["What is escrow?", "How does escrow work?"],
        "source": "rules",
    }


def _guest_deal_gate() -> dict:
    """The public (no account) route has no deals to ask about: say where
    guidance happens instead of starting it with no deal in hand."""
    return {
        "reply": ("I walk through Kenya Escrow step by step for one specific deal, so I can't start without "
                  "knowing which one. Open the order you want help with and ask me there - or sign in to "
                  "pick the order here. I can explain what escrow is and how it works right now, though."),
        "action": None,
        "suggestions": ["What is escrow?", "How does escrow work?"],
        "source": "rules",
    }


async def _escrow_deal_gate(
    db: AsyncSession, user_id: str, message: str, history: list[dict], language: str,
    *, channel: Optional[str] = None,
) -> dict:
    """The standalone Zeno screen with no deal in hand asked to be guided
    through paying with escrow: ask which ongoing deal it is and open that
    deal's own Zeno room. The app's deals are its negotiations; the web
    storefront's are its orders."""
    if channel == "web":
        orders = await _open_store_orders(db, user_id)
        if not orders:
            return _no_open_order()
        picked = [c for c in orders if _order_named(c, (message or "").lower())]
        if not picked and _AFFIRMATIVE.match((message or "").strip()):
            picked = _orders_asked_about(history, orders)
        if len(picked) == 1:
            return _open_order_turn(picked[0])
        return _order_choices_turn((picked or orders)[:MAX_CHOICES])

    partners = await _ongoing_partners(db, user_id)
    if not partners:
        return _no_ongoing_deal(language)
    picked = contacts.resolve(partners, message)
    if not picked and _AFFIRMATIVE.match((message or "").strip()):
        picked = _asked_about_deal(history, partners)
    if len(picked) == 1:
        return _open_deal_turn(picked[0], language)
    return _deal_choices_turn((picked or partners)[:MAX_CHOICES], language)


async def _visual_guide_turn(
    db: AsyncSession,
    user_id: str,
    message: str,
    history: list[dict],
    language: str,
    voice: bool,
    guide_context: Optional[dict],
    records: list[dict],
) -> dict:
    """One turn of the visual escrow guide (zeno_assistant/visual_guides).

    Uses the existing Zeno model (AIBrokerService.assistant_turn) with the
    provider manifest, reference screen facts and Stage 1 deal context in its
    prompt - never a hardcoded chat script. The engine validates which asset
    (if any) is attached; URLs come from the server manifest, never the model.
    """
    from api.routers.negotiate import _language_instruction  # router module; imported late
    manifest = visual_guides.manifest_for(
        (guide_context or {}).get("provider_id") if isinstance(guide_context, dict) else None
    ) or visual_guides.manifest_for("kenya_escrow")
    if manifest is None:
        return {"reply": _offline(language), "action": None, "source": "fallback"}
    name = await _first_name(db, user_id)
    out = await visual_guides.run_turn(
        manifest,
        message=message,
        history=history,
        voice=voice,
        language_instruction=_language_instruction(language),
        user_name=name,
        guide_context=guide_context,
        model_service=AIBrokerService(),
    )
    reply, blocked = _guard_visual_reply(manifest, out, message, records)
    used: dict = {"source": "model" if out["used_model"] else "rules", "visual_guide": out["visual_guide"]}
    if blocked:
        used["guarded"] = blocked
    if out.get("gap_enforced"):
        used["information_gap_enforced"] = True
    if out.get("fee_guarded"):
        used["fee_explanation_enforced"] = True
    return {
        "reply": reply,
        "action": None,
        "suggestions": out["suggestions"],
        **used,
    }


async def assistant_turn(
    db: AsyncSession,
    user_id: str,
    message: str,
    history: list[dict],
    language: str,
    voice: bool = False,
    listing_id: Optional[str] = None,
    image_base64: Optional[str] = None,
    screen_context: Optional[str] = None,
    guide_context: Optional[dict] = None,
    channel: Optional[str] = None,
) -> dict:
    # [screen_context]: the screen in front, when it is one Zeno knows
    # (conversation.SCREENS). Only the model hears of it; the walkthrough,
    # the scam answers and the commands below answer the same everywhere.
    screen = screen_context if screen_context in conversation.SCREENS else None
    # 0. Paying with escrow, step by step (escrow_walkthrough.py): before
    #    the commands, because "next", "done" and "back" only mean anything
    #    against the step the user is on - and before the judgement check,
    #    which would send "which one should I use?" to the model.
    # The providers BROKA lists change when an administrator suspends or
    # approves one; a turn sees the catalogue as of the last 30 seconds
    # (catalogue.refresh). Its own session read, closed before any model call.
    from api.domains.escrow_directory import repository as directory
    records = await catalogue.refresh(lambda: directory.load_stored(db))

    # Provider visual guide (Stage 2): before the classic 7-step text walkthrough
    # and the command fast path, so "Continue", "Back" and "I'm buying an Airtel
    # router..." stay inside the visual guide rather than triggering legacy steps
    # or a SEARCH/NAVIGATE command. Only engages for providers with a manifest.
    #
    # The visual guide walks through ONE deal, so it only runs here with a deal
    # in hand (the screen's deal context, or Stage 1 preparation): with none,
    # only a general "what is escrow / how it works" question or a control on
    # the introduction is answered; anything else is asked which ongoing deal
    # it means, and continues in that deal's own Zeno room (_escrow_deal_gate).
    if image_base64 is None and visual_guides.should_handle(message, history, guide_context):
        if (visual_guides.has_deal(guide_context)
                or visual_guides.is_general_escrow_question(message)
                or visual_guides.is_intro_control(message, history, guide_context)):
            return await _visual_guide_turn(db, user_id, message, history, language, voice,
                                            guide_context, records)
        return await _escrow_deal_gate(db, user_id, message, history, language, channel=channel)

    if not image_base64:
        walk = escrow_walkthrough.turn(intents.normalise(message), history)
        if walk is not None:
            return _walkthrough_turn(walk)
        # Known scam patterns get a written answer, not a model's opinion.
        # After the walkthrough, so "next" and "back" keep their meaning.
        found = fraud_guidance.reply_for(intents.normalise(message))
        if found is not None:
            return _scam_turn(found)

    # Asked from a listing buyers can no longer see (removed, unpaid or
    # lapsed): say so, without a model reading nothing.
    if listing_id and await listing_context.access(db, user_id, listing_id) == listing_context.GONE:
        return {"reply": _gone(language), "action": None, "source": "rules"}

    # 1. A plain command needs no model. A call or chat request only
    #    short-cuts when it names someone the user actually talks to -
    #    "call it a day" is not a request to ring someone called "it".
    #    Not with a photo attached: "help" or "sell" typed under a picture
    #    is a question about the picture, and the fast path can't see it.
    fast = None if image_base64 else intents.detect_fast(message)
    if fast:
        action = intents.clean_action(fast)
        if action["type"] != "NONE":
            if listing_id:
                # "Find me something similar": similar to this listing.
                action = await _aim_at_listing(db, user_id, listing_id, action)
            resolved, problem = await _resolve(db, user_id, action)
            if problem is None:
                reply = (_finding_similar(resolved, language)
                         if resolved.get("from_listing_id") and (resolved.get("slots") or {}).get("query")
                         else _confirmation(resolved, language))
                return {"reply": reply, "action": resolved, "source": "rules"}
            if problem == "choose":
                return {"reply": _choose(resolved["choices"], language), "action": resolved,
                        "source": "rules"}

    # 2. The model: conversation, and at most one proposed action - with the
    #    user's own data for the topics the question is about.
    from api.routers.negotiate import _language_instruction  # router module; imported late
    # Opened from a listing: what it says, loaded by id (listing_context.py)
    # - with what similar listings ask when the question is about price.
    about = (await listing_context.load(
        db, user_id, listing_id, market=listing_context.is_price_question(message, history))
        if listing_id else None)
    topics = knowledge.topics_for(message)
    if about is not None and not about["own"] and not _ABOUT_THEMSELF.search(message or ""):
        # "Is the seller trusted? Do they have good reviews?" asked from a
        # listing is about its seller. The asking user's own profile went
        # into the prompt for those words, as "what you know about this
        # user", beside the seller's figures - and could be read as the
        # seller's.
        topics = set()
    facts = await knowledge.gather(db, user_id, topics) if topics else {}
    # A question in the middle of the escrow walkthrough: the model is told
    # which step, and what the service publishes, so it answers about that.
    walking = escrow_walkthrough.in_progress(history)
    service = AIBrokerService()
    name = await _first_name(db, user_id)
    # Something to say after "hi" other than the same menu (conversation.py).
    now_is = conversation.moment()
    idea = (conversation.opener(screen=screen)
            if conversation.is_small_talk(message) and about is None else None)

    async def ask(known: dict[str, str], may_ask: bool) -> dict:
        return await service.assistant_turn(
            message=message,
            history=history,
            destinations=intents.destinations(),
            language_instruction=_language_instruction(language),
            user_name=name,
            voice=voice,
            facts=known,
            guides=guides.available(),
            topics=(knowledge.TOPIC_HELP if may_ask else None),
            listing=about,
            image_base64=image_base64,
            escrow=escrow_walkthrough.knowledge(walking) if walking else None,
            moment=now_is,
            opener=idea,
            # A listing the user asked about is what the conversation is
            # about, wherever they asked from.
            screen=conversation.screen_guidance(screen) if about is None else "",
        )

    calls = 1
    try:
        turn = await ask(facts, may_ask=True)
        action = intents.clean_action(turn.get("action"))
        # 3. The model asked for data it wasn't given: fetch it, ask once
        #    more, and stop there - a second NEED_INFO is not honoured.
        if action["type"] == "NEED_INFO":
            wanted = [t for t in action["topics"] if t not in facts]
            if wanted:
                facts = {**facts, **await knowledge.gather(db, user_id, wanted)}
            # Asked again even when what it wanted was already there: its
            # first reply may be empty, and without the option to ask it
            # answers with what it has.
            turn = await ask(facts, may_ask=False)
            calls = 2
            action = intents.clean_action(turn.get("action"))
            if action["type"] == "NEED_INFO":
                action = {"type": "NONE"}
    except Exception as exc:
        # Every provider down must not take the assistant with it: say that
        # this turn failed (the fast path above still runs).
        logger.warning("[zeno_assistant] model unavailable: %s", exc)
        return {"reply": _offline(language), "action": None, "source": "fallback"}

    used = {"facts": sorted(facts), "model_calls": calls}
    reply, blocked = _guarded((turn.get("reply") or "").strip(), records, message, bool(image_base64))
    if blocked:
        used["guarded"] = blocked
        # A turn whose words had to be replaced is not one whose proposed
        # action should run: it would be the model's say-so, on a turn the
        # guard has just shown it cannot be trusted on.
        return {"reply": reply, "action": None, "source": "model", **used}
    # The escrow guide is a conversation now, not a card: the model asking
    # for it starts the walkthrough, under whatever it said first.
    if action["type"] == "GUIDE" and action.get("guide") == "escrow":
        walk = escrow_walkthrough.start()
        return {**_walkthrough_turn(walk), "source": "model", **used,
                "reply": (reply + "\n\n" + walk["reply"]) if reply else walk["reply"]}
    if walking:
        used["suggestions"] = _RESUME
    elif escrow_walkthrough.mentions_escrow(message):
        used["suggestions"] = _OFFER_WALKTHROUGH
    if action["type"] == "NONE":
        return {"reply": reply or _offline(language), "action": None, "source": "model", **used}

    resolved, problem = await _resolve(db, user_id, action)
    if problem == "no_match":
        return {"reply": _no_match(action, language), "action": None, "source": "model", **used}
    if problem == "no_guide":
        return {"reply": reply or _offline(language), "action": None, "source": "model", **used}
    if problem == "choose":
        return {"reply": _choose(resolved["choices"], language), "action": resolved, "source": "model", **used}
    if about is not None and resolved["type"] in ("SEARCH", "FIND_FOR_ME"):
        # A search the model came up with while the seller's words were in
        # its prompt is offered, not run: a description must not be able to
        # carry a buyer off to a search they never asked for. A search the
        # user typed as a command took the fast path above and runs.
        resolved = await _aim_at_listing(db, user_id, listing_id, resolved)
        resolved = {**resolved, "requires_confirmation": True}
        return {"reply": reply or _offer(resolved, language), "action": resolved, "source": "model", **used}
    return {"reply": reply or _confirmation(resolved, language), "action": resolved, "source": "model", **used}
