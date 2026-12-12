"""How Zeno keeps a conversation fresh (2026-12-12).

Reported from a phone: whatever was said to it - "yooh", "hey, hey" - Zeno
answered "Hey Xavier! What are we doing today - buying, selling, or just
having a look around?", every time, in voice and in text. The prompt told
the model who Zeno is and what it can do, and nothing about how to talk, so
a greeting got the safest reply there is: the same menu.

The prompt now has rules against that (ai_broker/service.py, CONVERSATION),
and two things to talk about that cost no extra call and no database read:

  moment()   the day and the time of day in Nairobi, so "good evening" is
             right and a Friday night or the festive season can come up;
  opener()   for a message that is only a greeting, one idea to bring up,
             picked at random from what Zeno really does - a price check,
             a listing written from a photo, a watch that texts when a deal
             drops - so two greetings in a row do not get the same answer.

Greetings still fetch none of the user's own data (knowledge.py): a page of
numbers on every "hi" is what the topics exist to avoid.

2026-12-13: and where the user is. The app sends which screen is in front
when it is one Zeno knows how to help with (SCREENS: Home, Escrow Services);
screen_guidance() is BROKA's own text about it, for the prompt's trusted
part - never the user's words, never stored with the conversation. It is a
hint about what they may want, not an instruction to do anything.
"""
from __future__ import annotations

import random
import re
from datetime import datetime, timedelta
from typing import Optional

# Kenya is UTC+3 all year.
_NAIROBI = timedelta(hours=3)

# A message that is only a greeting or a how-are-you, in English, Swahili
# and Sheng - short, so "hi, find me a PS5" is a request, not small talk.
_GREETING = re.compile(
    r"^(?:hi+|hey+|hello+|hallo|helo|yo+|yoo+h?|yoh+|sup|wassup|whats ?up|what'?s up|howdy|hola|"
    r"niaje|niajeh?|sasa|mambo|vipi|habari|hujambo|sema|wozza|oya|"
    r"good (?:morning|afternoon|evening|day)|morning|evening|"
    r"how are you|how(?:'re| are) you doing|how'?s it going|how is it going|are you there|"
    r"you there|zeno)(?:[\s,!.?]+(?:hi+|hey+|zeno|bro|buddy|my friend|there|again|man|"
    r"how are you|vipi|sasa|mambo|poa|fiti|safi|yooh?|you|na wewe)?)*[\s,!.?😀-🙏👋✨]*$",
    re.IGNORECASE,
)


def is_small_talk(message: str) -> bool:
    text = (message or "").strip()
    return bool(text) and len(text) <= 40 and bool(_GREETING.match(text))


def moment(now: Optional[datetime] = None) -> str:
    """'Friday evening, 12 December' - Nairobi's day and time of day."""
    local = (now or datetime.utcnow()) + _NAIROBI
    hour = local.hour
    part = ("early morning" if hour < 5 else "morning" if hour < 12 else "afternoon" if hour < 17
            else "evening" if hour < 22 else "late night")
    return f"{local:%A} {part}, {local.day} {local:%B}"


# Each one a thing Zeno actually does, said as something worth a person's
# time - never a list of features.
_IDEAS = (
    "offer a quick price check on something they own or are eyeing",
    "mention you can write a listing for them straight from a photo",
    "offer to have the Buying Agent watch for a deal and text them when one drops",
    "ask what they are hunting for this week, with one concrete example (a phone, a sofa, a car)",
    "share one quick, specific tip for spotting a fake listing",
    "offer one line of advice for getting a better price when negotiating",
    "offer to check how reliable a seller they are talking to looks",
    "ask about something they are trying to get done today, and offer to take it off their hands",
)

_SEASONAL = {
    12: "ask, lightly, whether they are shopping for the festive season or getting ready for January",
    1: "ask whether January means back-to-school shopping or a fresh start on selling things they no longer use",
}


def opener(now: Optional[datetime] = None, rnd: Optional[random.Random] = None,
           screen: Optional[str] = None) -> str:
    """One thing to bring up after greeting back - on a screen Zeno knows,
    one about what that screen is for."""
    pick = rnd or random
    if screen in _SCREEN_IDEAS:
        return pick.choice(_SCREEN_IDEAS[screen])
    local = (now or datetime.utcnow()) + _NAIROBI
    ideas = list(_IDEAS)
    seasonal = _SEASONAL.get(local.month)
    if seasonal:
        ideas.append(seasonal)
    return pick.choice(ideas)


# ── The screen the user is on ────────────────────────────────────────────────

HOME, ESCROW_SERVICES = "home", "escrow_services"
SCREENS = (HOME, ESCROW_SERVICES)

_SCREEN_IDEAS = {
    HOME: (
        "ask what they are looking for today - the item, roughly what they want to spend and where they are",
        "offer to find them something on BROKA, and ask for the one detail that matters most: what it is",
    ),
    ESCROW_SERVICES: (
        "offer to explain how escrow keeps a payment safe, for a buyer or a seller",
        "offer to walk them through paying - or getting paid - with one of the independent escrow services",
    ),
}

_SCREEN_GUIDANCE = {
    HOME: (
        "WHERE THE USER IS: BROKA's Home screen - browsing the marketplace. This is a hint about what they "
        "may want, not something they said.\n"
        "- Lean towards helping them find something to buy on BROKA: work out what they want.\n"
        "- Before handing a hunt to the Buying Agent (FIND_FOR_ME), know at least WHAT they want, in words "
        "a search can use (\"a used iPhone 13\", not \"a listing\" or \"something\"). If they have not "
        "said, ask - one short question at a time: the item or category first, then their budget, then "
        "where they are, then anything that matters (condition, size, storage, brand). Once the item and "
        "their budget or area are known, offer the hunt with FIND_FOR_ME and a query in their words.\n"
        "- Comparing or choosing between options: ask what they are deciding between, or offer the hunt.\n"
        "- Never describe, price or promise a listing, seller or stock you have not been shown: the Buying "
        "Agent finds the real ones."
    ),
    ESCROW_SERVICES: (
        "WHERE THE USER IS: BROKA's Escrow Services screen - looking at the independent escrow services or "
        "learning how to pay or get paid through one. This is a hint, not a request to pay: never assume "
        "they are about to make a payment.\n"
        "- Lean towards explaining escrow and how to use an independent provider, for whichever side they "
        "are on: a buyer pays the provider, not the seller, and releases the money only after checking the "
        "item; a seller hands over only once the provider itself shows the money is held, and is paid when "
        "the buyer confirms. The provider holds the money and decides disputes.\n"
        "- BROKA is not one of the providers: it does not hold, move or guarantee money, and cannot confirm "
        "a payment. Make that distinction plain.\n"
        "- Compare providers only from the facts in FRAUD PREVENTION above; a fee or limit not stated there "
        "is unknown - say so and point to the provider's own site.\n"
        "- Offer the step-by-step walkthrough (the user can say \"walk me through paying with escrow\", or "
        "\"I'm selling - how do I get paid with escrow?\"), and name the scam patterns above where they fit."
    ),
}


def screen_guidance(screen: Optional[str]) -> str:
    """BROKA's own words about the screen [screen], for the prompt - or ""
    for a screen it does not know."""
    return _SCREEN_GUIDANCE.get(screen or "", "")
