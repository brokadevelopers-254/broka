"""Audit redaction keeps card numbers out without corrupting identifiers."""
from __future__ import annotations

import json

import pytest

from api.core.audit import format_audit_detail, redact_sensitive, redact_text

# A random UUID whose hyphen-separated groups happen to contain a 15-digit
# run (`4985-8865-7132880`). The PAN pattern used to rewrite the tail of the
# id, which made the over-allocation audit row unusable for reconciliation.
DEAL_ID = "f6d87b2a-9a3f-4985-8865-7132880d51fb"


def test_a_uuid_with_a_card_like_digit_run_is_left_intact():
    detail = (
        f"deal={DEAL_ID} paid->released took 1 unit(s) with 0 left "
        "(total=1 reserved=1 in_deals=0 sold_through_orders=0)"
    )
    assert redact_text(detail) == detail


def test_a_uuid_in_an_audit_detail_survives_formatting():
    detail = f"deal={DEAL_ID} paid->released"
    assert f"deal={DEAL_ID}" in format_audit_detail(detail, None, None)


def test_a_uuid_inside_a_structured_payload_is_left_intact():
    payload = {"deal_id": DEAL_ID, "nested": [DEAL_ID]}
    text = json.dumps(redact_sensitive(payload))
    assert DEAL_ID in text
    assert "[REDACTED_NUMBER]" not in text


@pytest.mark.parametrize("card", [
    "4111111111111111",        # 16 digits, unseparated
    "4111 1111 1111 1111",     # 16 digits, spaces
    "4111-1111-1111-1111",     # 16 digits, hyphens
    "378282246310005",         # 15-digit Amex
    "5500 0000 0000 0004",     # 16 digits, Mastercard
])
def test_real_card_numbers_are_still_redacted(card):
    redacted = redact_text(f"paid with card {card} today")
    assert card not in redacted
    assert "paid with card [REDACTED_NUMBER]" in redacted
    assert "today" in redacted


def test_a_card_number_next_to_a_uuid_is_redacted_without_touching_the_uuid():
    redacted = redact_text(f"deal={DEAL_ID} card 4111-1111-1111-1111")
    assert DEAL_ID in redacted
    assert "4111-1111-1111-1111" not in redacted
    assert redacted == f"deal={DEAL_ID} card [REDACTED_NUMBER]"


def test_bearer_tokens_are_still_redacted():
    redacted = redact_text(f"deal={DEAL_ID} Authorization: Bearer abc.def.ghi")
    assert DEAL_ID in redacted
    assert "Bearer abc.def.ghi" not in redacted
