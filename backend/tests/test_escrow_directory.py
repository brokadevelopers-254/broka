"""The provider directory's rules (api/domains/escrow_directory/): which
links are official, what counts as current, what an admin edit may and may
not do, what a public reader may see, and when a comparison may rank.

Plain Python, no database: the rules that protect a buyer from a wrong
website, a stale fee or a false "cheapest" are tested directly. The HTTP
layer on top is in test_escrow_directory_api.py.
"""
import copy
import json

import pytest

from api.domains.escrow_directory import (
    catalogue, compare, disclosures, freshness, links, projection, schema, seed,
)

ALLOW = seed.DEFAULT_PROVIDER_DOMAINS
TODAY = "2026-11-16"


def rec(pid: str) -> dict:
    return next(r for r in seed.records() if r["id"] == pid)


def verified(record: dict, on: str = "2026-11-10") -> dict:
    """[record] as an administrator would leave it after a full review."""
    record["status"] = "approved"
    record["pricing"]["last_verified"] = on
    record["pricing"]["additional_fees_may_apply"] = False
    record["trust"].update(identity_verification="verified", terms_review="verified",
                           pricing_review="verified", operational_test="passed",
                           last_verified=on, next_review="2027-02-01", reviewed_by="admin-1")
    record["identity"].update(legal_entity_name=record["identity"]["legal_entity_name"] or "Example Ltd",
                              legal_entity_confirmed=True)
    return record


# ── Links ────────────────────────────────────────────────────────────────

class TestOfficialLinks:
    @pytest.mark.parametrize("url", [
        "https://kenyaescrow.com@evil.example/",          # user-info: the browser goes to evil.example
        "https://user@kenyaescrow.com/",                   # right host, but user-info is never legitimate
        "https://user:secret@kenyaescrow.com/pricing",     # ...nor credentials in a link we hand out
        "https://kenyaescrow.com.evil.example/",          # ends in a name it doesn't own
        "https://evilkenyaescrow.com/",                    # contains the name
        "https://notkenyaescrow.com",
        "http://kenyaescrow.com/",                         # not https
        "https://kenyaescrow.com:8443/x",                  # odd port
        "https://xn--kenyaescrw-8cf.com/",                 # punycode look-alike
        "https://kenyaescrow.com/\n", "https://kenya escrow.com/", "https://kenyaescrow.com/\"x",
        "javascript:alert(1)", "data:text/html,x", "//kenyaescrow.com/", "kenyaescrow.com",
        "https://escrowkenya.com/",                         # the other company
        "https://sub.kenyaescrow.com/",                    # only the apex and www
        "", None, 5, "https://" + "a" * 400 + ".com",
    ])
    def test_a_look_alike_or_unsafe_address_is_never_official(self, url):
        assert links.official_url(url, "kenyaescrow.com") is None
        assert links.is_official_url(url, "kenyaescrow.com") is False

    @pytest.mark.parametrize("url,clean", [
        ("https://kenyaescrow.com", "https://kenyaescrow.com/"),
        ("https://www.kenyaescrow.com/pricing", "https://www.kenyaescrow.com/pricing"),
        ("https://KenyaEscrow.com:443/faq?x=1#top", "https://kenyaescrow.com/faq?x=1"),
    ])
    def test_the_provider_own_pages_are_official(self, url, clean):
        assert links.official_url(url, "kenyaescrow.com") == clean

    def test_a_domain_must_be_plain_and_on_the_deployments_list(self):
        assert links.is_domain("kenyaescrow.com") and links.is_domain("econfirm.co.ke")
        for bad in ("www.kenyaescrow.com", "KenyaEscrow.com", "xn--abc.com", "kenyaescrow", "a.b",
                    "kenya escrow.com", "", None, "kenyaescrow.com/", "kenyaescrow.com:80"):
            assert not links.is_domain(bad), bad
        assert links.domain_allowed("kenyaescrow.com", ALLOW)
        assert not links.domain_allowed("kenyaescrow.co.ke", ALLOW)
        assert not links.domain_allowed("evil.example", ALLOW)


# ── The seed ─────────────────────────────────────────────────────────────

class TestSeed:
    def test_every_seed_record_is_valid(self):
        for r in seed.records():
            assert schema.validate_record(r, ALLOW) == [], r["id"]

    def test_nothing_is_approved_or_verified_just_because_the_code_shipped(self):
        for r in seed.records():
            assert r["status"] in ("under_review", "suspended", "rejected"), r["id"]
            assert r["pricing"]["last_verified"] is None and r["trust"]["last_verified"] is None
            assert r["trust"]["pricing_review"] != "verified" and r["trust"]["identity_verification"] != "verified"
            assert r["trust"]["terms_review"] != "verified" and r["trust"]["operational_test"] != "passed"
            assert r["trust"]["reviewed_by"] is None and r["trust"]["next_review"] is None
            assert r["identity"]["legal_entity_confirmed"] is False, r["id"]   # no identity is verified
            assert schema.approval_blockers(r), r["id"]       # none can be approved as shipped

    def test_the_four_listed_providers_and_their_official_domains(self):
        listed = catalogue.listed(seed.records())
        assert [r["id"] for r in listed] == ["kenyaescrow", "kelele", "aminitrust", "tumalock"]
        assert {r["status"] for r in listed} == {"under_review"}
        assert {r["id"]: r["identity"]["canonical_domain"] for r in listed} == {
            "kenyaescrow": "kenyaescrow.com", "kelele": "kelele.co.ke",
            "aminitrust": "aminitrust.com", "tumalock": "tumalock.com"}
        urls = {r["id"]: r["identity"]["website_url"] for r in listed}
        assert urls["kenyaescrow"] == "https://kenyaescrow.com/"           # the owner's exact URL
        assert urls["kelele"] == "https://kelele.co.ke/escrow.html"
        assert urls["aminitrust"] == "https://aminitrust.com/"
        assert urls["tumalock"] == "https://www.tumalock.com/"             # its apex redirects to www

    def test_every_record_the_seed_holds_has_a_known_domain(self):
        assert {r["id"]: r["identity"]["canonical_domain"] for r in seed.records()} == {
            "kenyaescrow": "kenyaescrow.com", "kelele": "kelele.co.ke", "aminitrust": "aminitrust.com",
            "tumalock": "tumalock.com", "econfirm": "econfirm.co.ke", "lipasafe": "lipasafe.co.ke",
            "shikilia": "shikilia.co.ke", "escrowkenya": "escrowkenya.com"}

    def test_every_seed_domain_is_on_the_default_allowlist_and_the_setting_agrees(self):
        from api.core.config import settings
        assert {r["identity"]["canonical_domain"] for r in seed.records()} <= set(ALLOW)
        assert tuple(settings.escrow_provider_domains) == tuple(ALLOW)

    def test_escrow_kenya_is_suspended_and_never_listed_or_confused_with_kenya_escrow(self):
        suspended = rec("escrowkenya")
        assert suspended["status"] == "suspended"
        assert suspended["identity"]["canonical_domain"] == "escrowkenya.com"
        assert rec("kenyaescrow")["identity"]["canonical_domain"] == "kenyaescrow.com"
        listed_ids = [r["id"] for r in catalogue.listed(seed.records())]
        assert "escrowkenya" not in listed_ids
        confused = rec("kenyaescrow")["identity"]["confusable_with"]
        assert confused == [{"name": "Escrow Kenya", "domain": "escrowkenya.com", "note": confused[0]["note"]}]

    def test_the_owner_stated_facts_are_recorded_as_given(self):
        ke, ec, lp, sh = rec("kenyaescrow"), rec("econfirm"), rec("lipasafe"), rec("shikilia")
        assert (ke["conditions"]["min_amount"], ke["conditions"]["max_amount"]) == (50, 240000)
        assert ke["conditions"]["registration_required"] is False
        assert ke["pricing"]["absorbs_mpesa_fees"] is True
        assert ke["pricing"]["disclosure"] == "published_tiered"
        assert ec["pricing"]["commission"]["percent"] == "1"
        assert (ec["conditions"]["min_amount"], ec["conditions"]["max_amount"]) == (100, 500000)
        assert ec["identity"]["terms_url"] == "https://econfirm.co.ke/terms-and-conditions"
        assert ec["pricing"]["source_url"] == "https://econfirm.co.ke/tariffs"
        assert any("fully functional beta" in t for t in ec["protection"]["notable_terms"])
        assert lp["conditions"]["registration_required"] is True and lp["conditions"]["kyc_required"] is True
        assert lp["identity"]["legal_entity_name"] == "Holda Fintech Technologies Limited"
        assert lp["protection"]["auto_release"]["can_occur"] is True
        assert "not covered by deposit insurance" in lp["protection"]["deposit_insurance"]
        assert sh["conditions"]["min_amount"] == 10
        assert "24 to 48 hours" in sh["protection"]["dispute_timeframe"]
        assert "24-hour" in sh["protection"]["buyer_protection"]

    def test_unknowns_are_left_blank_not_filled_in(self):
        sh, lp, ec = rec("shikilia"), rec("lipasafe"), rec("econfirm")
        assert sh["pricing"]["commission"] is None and lp["pricing"]["commission"] is None
        assert sh["conditions"]["max_amount"] is None and lp["conditions"]["min_amount"] is None
        assert ec["conditions"]["registration_required"] is None and ec["conditions"]["kyc_required"] is None
        for r in seed.records():
            assert r["conditions"]["categories"] is None            # never documented in the research
            assert r["identity"]["contact_email"] is None and r["identity"]["contact_phone"] is None
            # A provider is said to have no other fees only if it says so; TumaLock's terms say the
            # opposite (a conflict fee in disputes), and that is the one place this is not blank.
            expected = True if r["id"] == "tumalock" else None
            assert r["pricing"]["additional_fees_may_apply"] is expected, r["id"]
            assert r["conditions"]["kyc_required"] in (None, True), r["id"]    # nobody is recorded as "no ID check"

    def test_econfirms_payout_reserve_is_declared_but_unloaded(self):
        reserve = rec("econfirm")["pricing"]["payout_fees"][0]
        assert reserve["estimated"] is True and reserve["documented"] is False
        assert set(reserve["by_destination"]) == {"phone", "till"}
        assert all(body == {} for body in reserve["by_destination"].values())

    def test_the_two_names_the_brief_gave_for_unresolved_entities_are_kept(self):
        assert "Confirm Delegence Solutions" in rec("econfirm")["identity"]["legal_entity_name"]
        note = rec("shikilia")["identity"]["operator_note"]
        for name in ("Jeno-tech Solutions", "Jo-Jo Mani Investment", "Travel Pay"):
            assert name in note
        assert rec("shikilia")["identity"]["legal_entity_name"] is None
        assert rec("kenyaescrow")["identity"]["legal_entity_name"] is None


# Kenya Escrow's published bands, copied from https://kenyaescrow.com/pricing on 2026-12-09 and
# independently of seed.py, so a change to the seed's figures fails here and is not waved through.
KENYA_ESCROW_BANDS = [
    (50, 100, "10", "10"), (101, 500, "10", "19"), (501, 1000, "6", "40"), (1001, 5000, "5.4", "46"),
    (5001, 10000, "4.7", "81"), (10001, 25000, "4", "151"), (25001, 50000, "3.7", "226"),
    (50001, 100000, "3.3", "440"), (100001, 150000, "2.8", "955"), (150001, 200000, "2.65", "1190"),
    (200001, 240000, "0.3", "5905"),
]


class TestTheSelectedProviders:
    def test_kenya_escrow_keeps_its_published_fees_and_limits_exactly(self):
        ke = rec("kenyaescrow")
        assert [(t["min"], t["max"], t["percent"], t["fixed"]) for t in ke["pricing"]["commission"]["tiers"]] == \
            KENYA_ESCROW_BANDS
        assert (ke["conditions"]["min_amount"], ke["conditions"]["max_amount"]) == (50, 240000)
        assert ke["pricing"]["disclosure"] == "published_tiered" and ke["pricing"]["absorbs_mpesa_fees"] is True

    def test_the_stable_ids_are_the_ones_the_app_and_site_ask_for(self):
        assert [r["id"] for r in catalogue.listed(seed.records())] == ["kenyaescrow", "kelele", "aminitrust", "tumalock"]

    def test_kelele_publishes_a_fee_this_calculator_cannot_express_so_none_is_estimated(self):
        kl = rec("kelele")
        assert kl["pricing"]["disclosure"] == "under_review" and kl["pricing"]["commission"] is None
        # The formula is shown as its own words, with the reason no estimate follows.
        note = kl["pricing"]["public_note"]
        assert "2.5%" in note and "KSh 200" in note and "KSh 5,000" in note and "cannot apply" in note
        est = fees_estimate(kl, 1000)
        assert est["status"] == "unavailable" and est["total_buyer_payment"] is None

    def test_kelele_is_not_recorded_as_proven_to_settle(self):
        kl = rec("kelele")
        assert kl["trust"]["operational_test"] == "not_started" and kl["trust"]["pricing_review"] == "pending"
        assert kl["identity"]["legal_entity_confirmed"] is False
        # Its manual Paybill funding step is stated; the Paybill number itself never is.
        assert any("Paybill" in line and "reference" in line for line in kl["conditions"]["other"])
        assert kl["conditions"]["payment_methods"] == ["mpesa_paybill"]
        assert "522533" not in json.dumps(seed.records()), "a Paybill number must never be in the catalogue"
        # What its page claims about itself is not repeated as BROKA's statement in anything public.
        assert "licens" not in json.dumps(projection.public_view(kl, TODAY)).lower()

    def test_aminitrust_requires_an_account_and_publishes_two_and_a_half_percent(self):
        am = rec("aminitrust")
        assert am["conditions"]["registration_required"] is True
        assert am["transaction_setup"]["account_registration"] == {"buyer": True, "seller": True}
        assert am["pricing"]["disclosure"] == "published_percentage"
        assert am["pricing"]["commission"]["percent"] == "2.5" and am["pricing"]["commission"]["payer"] == "either"
        est = fees_estimate(am, 100000)
        assert est["commission"] == 2500
        # It does not say whether M-Pesa's own charges are extra, so no total is invented.
        assert est["status"] == "partial" and est["total_buyer_payment"] is None
        assert am["pricing"]["absorbs_mpesa_fees"] is None and am["pricing"]["additional_fees_may_apply"] is None

    def test_tumalock_uses_the_domain_its_own_site_and_store_listing_give(self):
        tl = rec("tumalock")
        assert tl["identity"]["canonical_domain"] == "tumalock.com"
        assert tl["identity"]["website_url"] == "https://www.tumalock.com/"
        assert links.is_official_url("https://www.tumalock.com/terms", "tumalock.com")
        assert not links.is_official_url("https://tumalock.co.ke/", "tumalock.com")
        assert not links.is_official_url("https://tumalock.com.evil.example/", "tumalock.com")

    def test_tumalock_is_not_called_app_free_or_browser_ready_without_a_test(self):
        tl = rec("tumalock")
        notes = " ".join(tl["transaction_setup"]["notes"])
        assert "has not tested" in notes and "mobile browser" in notes
        for text in (json.dumps(projection.public_view(tl, TODAY)), json.dumps(projection.legacy_view(tl))):
            for phrase in ("app-free", "no app", "without an app", "no download", "browser only"):
                assert phrase not in text.lower(), phrase
        assert tl["trust"]["operational_test"] == "not_started"

    def test_tumalock_publishes_a_fee_range_not_a_formula_and_a_dispute_fee(self):
        tl = rec("tumalock")
        assert tl["pricing"]["disclosure"] == "under_review" and tl["pricing"]["commission"] is None
        assert "KSh 10" in tl["pricing"]["public_note"] and "KSh 249,000" in tl["pricing"]["public_note"]
        assert tl["pricing"]["additional_fees_may_apply"] is True            # its terms mention a conflict fee
        assert (tl["conditions"]["min_amount"], tl["conditions"]["max_amount"]) == (None, None)
        assert fees_estimate(tl, 5000)["status"] == "unavailable"

    def test_every_new_provider_names_an_operator_without_confirming_it(self):
        for pid, name in (("kelele", "Kelele Entertainment"), ("aminitrust", "Amini Vertex Limited"),
                          ("tumalock", "Tumalock Escrow Limited")):
            identity = rec(pid)["identity"]
            assert identity["legal_entity_name"] == name and identity["legal_entity_confirmed"] is False
            assert "has not confirmed" in identity["operator_note"]
            assert projection.public_view(rec(pid), TODAY)["identity"]["legal_entity_label"].startswith(
                "Operator named by the provider")

    def test_every_new_providers_addresses_are_on_its_own_domain(self):
        for pid in ("kelele", "aminitrust", "tumalock"):
            r = rec(pid)
            domain = r["identity"]["canonical_domain"]
            urls = [r["identity"][k] for k in ("website_url", "terms_url", "privacy_url")]
            urls += [s["url"] for s in r["trust"]["sources"]]
            assert all(links.is_official_url(u, domain) for u in urls), pid


class TestTransactionSetup:
    """What a provider needs about the other person (transaction_setup): validated, shown the same in
    both responses, never softened, and a change to it voids the terms review."""

    def errors(self, **setup):
        r = schema.merge_patch(rec("kenyaescrow"), {"transaction_setup": setup})
        return schema.validate_record(r, ALLOW)

    # ── validation ──
    @pytest.mark.parametrize("value", ["mandatory", "Required", "yes", "", None, True, 1, ["required"]])
    def test_a_field_requirement_must_be_one_of_the_four_words(self, value):
        errs = self.errors(counterparty_fields={"email": value})
        assert any("counterparty_fields.email" in e and "must be one of" in e for e in errs), value

    @pytest.mark.parametrize("value", ["required", "optional", "not_required", "unknown"])
    def test_each_allowed_requirement_is_accepted(self, value):
        assert self.errors(counterparty_fields={"full_name": value, "phone": value, "email": value}) == []

    def test_an_account_flag_is_true_false_or_null_and_nothing_else(self):
        for bad in ("yes", "true", 1, 0, "required", [], {}):
            errs = self.errors(account_registration={"buyer": bad})
            assert any("account_registration.buyer" in e for e in errs), bad
        # The three allowed values, on a provider whose registration_required is null so that the
        # consistency rule (below) has nothing to contradict.
        for ok in (True, False, None):
            r = schema.merge_patch(rec("kelele"), {"transaction_setup": {"account_registration": {"buyer": ok}}})
            assert schema.validate_record(r, ALLOW) == [], ok

    def test_an_unknown_key_anywhere_in_the_section_is_refused(self):
        assert any("transaction_setup.mobile_app" in e for e in self.errors(mobile_app=False))
        assert any("counterparty_fields.address" in e for e in self.errors(counterparty_fields={"address": "required"}))
        assert any("account_registration.agent" in e for e in self.errors(account_registration={"agent": True}))

    def test_every_field_must_be_stated_even_if_only_as_unknown(self):
        r = rec("kenyaescrow")
        del r["transaction_setup"]["counterparty_fields"]["email"]
        del r["transaction_setup"]["account_registration"]["seller"]
        errs = schema.validate_record(r, ALLOW)
        assert any("counterparty_fields.email: required" in e for e in errs)
        assert any("account_registration.seller: required" in e for e in errs)

    def test_the_section_itself_is_required_and_must_be_an_object(self):
        r = rec("kenyaescrow")
        del r["transaction_setup"]
        assert any("transaction_setup: required object missing" in e for e in schema.validate_record(r, ALLOW))
        for junk in ("required", [], 5, None):
            r["transaction_setup"] = junk
            assert schema.validate_record(r, ALLOW), junk

    def test_notes_are_short_lines_of_text_and_few(self):
        assert any("notes" in e for e in self.errors(notes="one long string"))
        assert any("notes" in e for e in self.errors(notes=[1, 2]))
        assert any("at most 4" in e for e in self.errors(notes=["a"] * 5))
        assert any("longer than 240" in e for e in self.errors(notes=["x" * 241]))
        assert any("control characters" in e for e in self.errors(notes=["bad\x00line"]))
        assert self.errors(notes=["a short line"]) == []

    def test_a_record_cannot_say_both_no_account_and_an_account_is_needed(self):
        errs = self.errors(account_registration={"buyer": True})      # Kenya Escrow: registration_required is False
        assert any("says no account is needed" in e for e in errs)
        r = rec("aminitrust")                                           # registration_required is True
        r["transaction_setup"]["account_registration"] = {"buyer": False, "seller": False}
        assert any("says an account is needed" in e for e in schema.validate_record(r, ALLOW))
        # null never contradicts: Kelele's buyer is unknown beside a seller who needs none.
        assert schema.validate_record(rec("kelele"), ALLOW) == []

    def test_the_blank_record_and_blank_helper_say_unknown_not_optional(self):
        blank = schema.blank_record("newco", "NewCo", "econfirm.co.ke")["transaction_setup"]
        assert blank == {"counterparty_fields": {"full_name": "unknown", "phone": "unknown", "email": "unknown"},
                         "account_registration": {"buyer": None, "seller": None}, "notes": []}
        assert blank == schema.blank_transaction_setup()

    # ── what the seed says, per provider ──
    def test_each_provider_records_its_own_requirements_not_a_template(self):
        got = {pid: rec(pid)["transaction_setup"]["counterparty_fields"] for pid in
               ("kenyaescrow", "kelele", "aminitrust", "tumalock")}
        assert got["kenyaescrow"] == {"full_name": "not_required", "phone": "required", "email": "not_required"}
        assert got["kelele"] == {"full_name": "optional", "phone": "optional", "email": "optional"}
        assert got["aminitrust"] == {"full_name": "unknown", "phone": "optional", "email": "optional"}
        assert got["tumalock"] == {"full_name": "required", "phone": "required", "email": "required"}
        assert len({json.dumps(v, sort_keys=True) for v in got.values()}) == 4

    def test_account_requirements_per_provider(self):
        accounts = {pid: rec(pid)["transaction_setup"]["account_registration"] for pid in
                    ("kenyaescrow", "kelele", "aminitrust", "tumalock")}
        assert accounts == {"kenyaescrow": {"buyer": False, "seller": False},
                            "kelele": {"buyer": None, "seller": False},
                            "aminitrust": {"buyer": True, "seller": True},
                            "tumalock": {"buyer": True, "seller": True}}

    def test_retired_and_suspended_providers_record_nothing_about_setup(self):
        for pid in ("econfirm", "lipasafe", "shikilia", "escrowkenya"):
            assert rec(pid)["transaction_setup"] == schema.blank_transaction_setup(), pid

    # ── projection: one source for both responses ──
    def test_the_new_and_legacy_responses_expose_the_same_setup(self):
        for r in catalogue.listed(seed.records()):
            new = projection.public_view(r, TODAY)["transaction_setup"]
            legacy = projection.legacy_view(r)["transaction_setup"]
            assert new == legacy, r["id"]
            assert set(new) == {"counterparty_fields", "account_registration", "notes", "verified_by_broka"}

    def test_unknown_stays_unknown_and_is_never_called_verified(self):
        view = projection.public_view(rec("aminitrust"), TODAY)["transaction_setup"]
        assert view["counterparty_fields"]["full_name"] == "unknown"
        assert view["verified_by_broka"] is False
        assert projection.public_view(rec("kelele"), TODAY)["transaction_setup"]["account_registration"]["buyer"] is None
        for pid in ("kenyaescrow", "kelele", "aminitrust", "tumalock"):
            assert projection.public_view(rec(pid), TODAY)["transaction_setup"]["verified_by_broka"] is False, pid

    def test_only_a_verified_terms_review_makes_the_setup_verified_and_an_edit_takes_it_back(self):
        r = verified(rec("kenyaescrow"))
        assert projection.public_view(r, TODAY)["transaction_setup"]["verified_by_broka"] is True
        edited = schema.merge_patch(r, {"transaction_setup": {"counterparty_fields": {"email": "required"}}})
        out, cleared = schema.apply_edit_consequences(r, edited)
        assert projection.public_view(out, TODAY)["transaction_setup"]["verified_by_broka"] is False
        assert "terms review" in cleared

    def test_the_view_is_a_copy_so_a_reader_cannot_change_the_record(self):
        r = rec("tumalock")
        view = projection.public_view(r, TODAY)
        view["transaction_setup"]["counterparty_fields"]["email"] = "not_required"
        view["transaction_setup"]["notes"].append("injected")
        assert r["transaction_setup"]["counterparty_fields"]["email"] == "required"
        assert "injected" not in r["transaction_setup"]["notes"]

    # ── an edit to it is an edit to the terms ──
    def test_changing_a_requirement_clears_the_terms_review_and_unapproves(self):
        before = verified(rec("kenyaescrow"))
        after = schema.merge_patch(before, {"transaction_setup": {"counterparty_fields": {"full_name": "required"}}})
        assert "terms" in schema.changed_areas(before, after)
        out, cleared = schema.apply_edit_consequences(before, after)
        assert out["trust"]["terms_review"] == "pending" and out["trust"]["last_verified"] is None
        assert out["status"] == "under_review" and "terms review" in cleared
        # ...but it leaves the pricing and identity checks alone: it is not a fee or an identity change.
        assert out["trust"]["pricing_review"] == "verified" and out["trust"]["identity_verification"] == "verified"
        assert out["pricing"]["last_verified"] == "2026-11-10"

    @pytest.mark.parametrize("patch", [
        {"notes": ["a different note"]},
        {"counterparty_fields": {"phone": "optional"}},
    ])
    def test_a_changed_note_or_field_clears_the_terms_review_too(self, patch):
        before = verified(rec("kenyaescrow"))
        after = schema.merge_patch(before, {"transaction_setup": patch})
        assert after["transaction_setup"] != before["transaction_setup"]
        out, cleared = schema.apply_edit_consequences(before, after)
        assert out["trust"]["terms_review"] == "pending" and "terms review" in cleared

    def test_saving_the_same_setup_again_clears_nothing(self):
        """Re-sending the values already there is not a change, so a review is not thrown away for it."""
        before = verified(rec("kenyaescrow"))
        after = schema.merge_patch(before, {"transaction_setup": {"account_registration": {"buyer": False}}})
        assert after["transaction_setup"] == before["transaction_setup"]
        out, cleared = schema.apply_edit_consequences(before, after)
        assert cleared == [] and out["trust"]["terms_review"] == "verified" and out["status"] == "approved"

    def test_an_edit_cannot_set_the_setup_to_something_invalid(self):
        before = rec("kenyaescrow")
        bad = schema.merge_patch(before, {"transaction_setup": {"counterparty_fields": {"phone": "maybe"}}})
        assert schema.validate_record(bad, ALLOW)

    # ── records that predate the section ──
    def test_a_stored_record_without_the_section_reads_as_not_documented_not_as_invalid(self):
        old = rec("kenyaescrow")
        del old["transaction_setup"]
        assert schema.validate_record(old, ALLOW)                       # strict on its own...
        healed = schema.with_defaults(old)
        assert schema.validate_record(healed, ALLOW) == []              # ...but readable after the default
        assert healed["transaction_setup"] == schema.blank_transaction_setup()
        assert "transaction_setup" not in old                           # the input is not modified

    def test_the_default_never_imports_the_seeds_values_under_an_old_review(self):
        """A stored Kenya Escrow row that an administrator verified before this existed must not
        start showing the seed's requirements as if that review had covered them."""
        old = verified(rec("kenyaescrow"))
        del old["transaction_setup"]
        view = projection.public_view(old, TODAY)["transaction_setup"]
        assert view["counterparty_fields"] == {"full_name": "unknown", "phone": "unknown", "email": "unknown"}
        assert view["account_registration"] == {"buyer": None, "seller": None}
        assert "counterparty_requirements" in projection.public_view(old, TODAY)["undocumented"]

    def test_with_defaults_fills_only_what_is_absent(self):
        r = rec("tumalock")
        del r["transaction_setup"]["notes"]
        del r["transaction_setup"]["counterparty_fields"]["email"]
        healed = schema.with_defaults(r)["transaction_setup"]
        assert healed["notes"] == [] and healed["counterparty_fields"]["email"] == "unknown"
        assert healed["counterparty_fields"]["phone"] == "required"      # what was there is kept
        assert schema.with_defaults("not a record") == "not a record"    # junk is left for the validator

    def test_a_malformed_section_is_not_repaired_by_the_default(self):
        r = rec("kenyaescrow")
        r["transaction_setup"]["counterparty_fields"]["phone"] = "maybe"
        assert schema.validate_record(schema.with_defaults(r), ALLOW)


class TestRetiredProviders:
    RETIRED = ("econfirm", "lipasafe", "shikilia")

    def test_they_are_rejected_not_deleted_and_keep_their_ids_and_domains(self):
        for pid in self.RETIRED:
            r = rec(pid)
            assert r["status"] == "rejected", pid
            assert r["identity"]["canonical_domain"] == f"{pid}.co.ke"
            assert "RETIRED" in r["trust"]["internal_notes"]      # an admin reading the record sees why

    def test_they_are_in_no_public_response_at_all(self):
        records = seed.records()
        payloads = {
            "catalogue": catalogue.public_catalogue(records, TODAY),
            "compare": catalogue.compare_providers(records, TODAY, amount=5000, sort="lowest_fee"),
            "legacy": [projection.legacy_view(r) for r in catalogue.listed(records)],
        }
        for name, payload in payloads.items():
            text = json.dumps(payload).lower()
            for needle in ("econfirm", "e-confirm", "lipasafe", "shikilia"):
                assert needle not in text, (name, needle)

    def test_a_rejected_provider_has_no_public_notice_so_it_is_not_even_named(self):
        for pid in self.RETIRED:
            assert rec(pid).get("public_notice") is None, pid
        assert [n["id"] for n in catalogue.unlisted_notices(seed.records())] == ["escrowkenya"]

    def test_escrow_kenya_stays_suspended_and_off_the_list(self):
        r = rec("escrowkenya")
        assert r["status"] == "suspended" and r["identity"]["canonical_domain"] == "escrowkenya.com"
        assert "escrowkenya" not in [x["id"] for x in catalogue.listed(seed.records())]


def fees_estimate(record: dict, amount: int) -> dict:
    from api.domains.escrow_directory import fees
    return fees.estimate(record, amount)


# ── Validation ───────────────────────────────────────────────────────────

class TestValidation:
    def errors(self, **patch):
        r = rec("kenyaescrow")
        r = schema.merge_patch(r, patch)
        return schema.validate_record(r, ALLOW)

    def test_a_domain_outside_the_allowlist_is_refused(self):
        errs = self.errors(identity={"canonical_domain": "evil.example",
                                     "website_url": "https://evil.example/"})
        assert any("approved provider domains" in e for e in errs)

    @pytest.mark.parametrize("key", ["website_url", "terms_url", "privacy_url", "logo_url"])
    def test_every_identity_url_must_be_on_the_providers_domain(self, key):
        errs = self.errors(identity={key: "https://evil.example/kenyaescrow"})
        assert any(f"identity.{key}" in e for e in errs)

    def test_pricing_and_source_urls_must_be_on_the_providers_domain(self):
        assert any("pricing.source_url" in e for e in self.errors(pricing={"source_url": "https://evil.example/p"}))
        assert any("pricing.quote_url" in e for e in self.errors(pricing={"quote_url": "http://kenyaescrow.com/"}))
        errs = self.errors(trust={"sources": [{"label": "x", "url": "https://evil.example/"}]})
        assert any("trust.sources[1].url" in e for e in errs)

    def test_a_fee_cannot_sit_beside_no_fee_published(self):
        for disclosure in ("quote_required", "not_disclosed", "under_review"):
            errs = self.errors(pricing={"disclosure": disclosure})
            assert any("must not carry fee figures" in e for e in errs), disclosure

    def test_a_published_fee_needs_its_formula_and_its_source(self):
        lp = schema.merge_patch(rec("lipasafe"), {"pricing": {"disclosure": "published_percentage"}})
        assert any("commission" in e for e in schema.validate_record(lp, ALLOW))
        ke = rec("kenyaescrow")
        ke["pricing"]["source_url"] = None
        assert any("needs the page it was read from" in e for e in schema.validate_record(ke, ALLOW))

    def test_the_band_table_must_match_the_advertised_limits(self):
        errs = self.errors(conditions={"max_amount": 250000})
        assert any("last band ends at 240000" in e for e in errs)
        errs = self.errors(conditions={"min_amount": 10})
        assert any("first band starts at 50" in e for e in errs)

    @pytest.mark.parametrize("patch,expect", [
        ({"status": "live"}, "status"),
        ({"display_name": ""}, "display_name"),
        ({"id": "Bad Id"}, "id"),
        ({"pricing": {"disclosure": "free"}}, "pricing.disclosure"),
        ({"pricing": {"currency": "USD"}}, "currency"),
        ({"conditions": {"min_amount": -1}}, "min_amount"),
        ({"conditions": {"payment_methods": ["bitcoin"]}}, "payment_methods"),
        ({"conditions": {"registration_required": "yes"}}, "registration_required"),
        ({"trust": {"pricing_review": "great"}}, "trust.pricing_review"),
        ({"trust": {"last_verified": "yesterday"}}, "last_verified"),
        ({"identity": {"contact_email": "not an email"}}, "contact_email"),
        ({"identity": {"legal_entity_confirmed": True, "legal_entity_name": None}}, "legal_entity_confirmed"),
        ({"identity": {"confusable_with": [{"name": "X", "domain": "kenyaescrow.com"}]}}, "itself"),
        ({"tagline": "x" * 200}, "tagline"),
        ({"protection": {"how_funds_are_held": "bad\x00text"}}, "control characters"),
    ])
    def test_malformed_fields_are_refused(self, patch, expect):
        assert any(expect in e for e in self.errors(**patch)), patch

    def test_garbage_is_refused_not_crashed_on(self):
        for bad in (None, [], "x", 5, {}, {"identity": {}}):
            assert schema.validate_record(bad, ALLOW)

    def test_a_blank_draft_is_valid(self):
        draft = schema.blank_record("newco", "NewCo", "econfirm.co.ke")
        draft["id"] = "newco"
        assert schema.validate_record(draft, ALLOW) == []


# ── What an edit may do ──────────────────────────────────────────────────

class TestEditing:
    def test_an_edit_cannot_set_its_own_verification(self):
        sneaky = {"status": "approved", "trust": {"pricing_review": "verified", "last_verified": "2026-11-16"},
                  "pricing": {"last_verified": "2026-11-16"}}
        assert schema.protected_paths_in(sneaky) == [
            "pricing.last_verified", "status", "trust.last_verified", "trust.pricing_review"]
        assert schema.protected_paths_in({"tagline": "x", "pricing": {"public_note": "y"}}) == []
        assert schema.protected_paths_in({"trust": {"internal_notes": "n"}}) == []

    def test_changing_a_fee_clears_the_pricing_check_and_unapproves(self):
        before = verified(rec("kenyaescrow"))
        after = schema.merge_patch(before, {"pricing": {"additional_fees_may_apply": True}})
        out, cleared = schema.apply_edit_consequences(before, after)
        assert out["pricing"]["last_verified"] is None
        assert out["trust"]["pricing_review"] == "pending" and out["trust"]["last_verified"] is None
        assert out["status"] == "under_review"
        assert "pricing review" in cleared and any("approval" in c for c in cleared)
        assert freshness.pricing_freshness(out, TODAY)["state"] == freshness.UNVERIFIED

    def test_changing_a_band_is_a_fee_change(self):
        before = verified(rec("kenyaescrow"))
        tiers = copy.deepcopy(before["pricing"]["commission"]["tiers"])
        tiers[0]["fixed"] = "11"
        after = schema.merge_patch(before, {"pricing": {"commission": {"tiers": tiers}}})
        out, cleared = schema.apply_edit_consequences(before, after)
        assert "pricing" in schema.changed_areas(before, after) and "pricing review" in cleared
        assert out["pricing"]["commission"]["tiers"][0]["fixed"] == "11"

    def test_changing_limits_or_protection_clears_the_terms_check(self):
        before = verified(rec("kenyaescrow"))
        for patch in ({"conditions": {"registration_required": True}},
                      {"protection": {"refund_conditions": "Within 24 hours."}},
                      {"identity": {"terms_url": "https://kenyaescrow.com/terms"}}):
            after = schema.merge_patch(before, patch)
            out, cleared = schema.apply_edit_consequences(before, after)
            assert out["trust"]["terms_review"] == "pending" and out["status"] == "under_review", patch

    def test_changing_the_legal_entity_clears_the_identity_check(self):
        before = verified(rec("lipasafe"))
        after = schema.merge_patch(before, {"identity": {"legal_entity_name": "Other Ltd"}})
        out, cleared = schema.apply_edit_consequences(before, after)
        assert out["trust"]["identity_verification"] == "pending" and "identity verification" in cleared

    def test_a_wording_only_edit_leaves_the_review_standing(self):
        before = verified(rec("kenyaescrow"))
        after = schema.merge_patch(before, {"tagline": "New tagline", "public_notice": "Note",
                                            "pricing": {"public_note": "New note"},
                                            "trust": {"internal_notes": "Checked again."}})
        out, cleared = schema.apply_edit_consequences(before, after)
        assert cleared == [] and out["status"] == "approved" and out["pricing"]["last_verified"] == "2026-11-10"

    def test_merge_patch_merges_objects_replaces_lists_and_null_clears(self):
        base = rec("kenyaescrow")
        out = schema.merge_patch(base, {"conditions": {"payment_methods": ["mpesa"], "other": []},
                                        "identity": {"contact_email": None}})
        assert out["conditions"]["payment_methods"] == ["mpesa"] and out["conditions"]["other"] == []
        assert out["conditions"]["max_amount"] == 240000                    # untouched sibling
        assert base["conditions"]["payment_methods"] == ["mpesa_stk_push"]   # the base is not modified

    def test_commission_is_replaced_whole_not_merged(self):
        """Merging two fee rules key by key would leave a percent from one and
        tiers from the other: a formula nobody published."""
        base = rec("kenyaescrow")
        out = schema.merge_patch(base, {"pricing": {"commission": {"label": "Fee", "percent": "2"}}})
        assert out["pricing"]["commission"] == {"label": "Fee", "percent": "2"}


class TestApprovalAndTransitions:
    def test_a_fully_reviewed_record_can_be_approved(self):
        r = verified(rec("kenyaescrow"))
        r["status"] = "under_review"
        r["identity"].update(terms_url="https://kenyaescrow.com/terms", privacy_url="https://kenyaescrow.com/privacy")
        assert schema.approval_blockers(r) == []

    @pytest.mark.parametrize("mutate,expect", [
        (lambda r: r["trust"].update(identity_verification="pending"), "identity has not been verified"),
        (lambda r: r["identity"].update(legal_entity_confirmed=False), "legal entity"),
        (lambda r: r["identity"].update(legal_entity_name=None), "legal entity"),
        (lambda r: r["trust"].update(terms_review="pending"), "terms have not been reviewed"),
        (lambda r: r["trust"].update(pricing_review="failed"), "pricing has not been reviewed"),
        (lambda r: r["pricing"].update(last_verified=None), "pricing has no verification date"),
        (lambda r: r["trust"].update(operational_test="pending"), "no operational test"),
        (lambda r: r["trust"].update(last_verified=None), "no verification date"),
        (lambda r: r["trust"].update(next_review=None), "no next review date"),
        (lambda r: r["trust"].update(sources=[]), "no source references"),
        (lambda r: r["identity"].update(terms_url=None), "terms URL is missing"),
        (lambda r: r["identity"].update(privacy_url=None), "privacy policy URL is missing"),
    ])
    def test_each_missing_check_blocks_approval(self, mutate, expect):
        r = verified(rec("kenyaescrow"))
        r["identity"].update(terms_url="https://kenyaescrow.com/terms", privacy_url="https://kenyaescrow.com/privacy")
        mutate(r)
        assert any(expect in b for b in schema.approval_blockers(r)), schema.approval_blockers(r)

    @pytest.mark.parametrize("current,target,ok", [
        ("draft", "under_review", True), ("under_review", "approved", True),
        ("under_review", "suspended", True), ("approved", "suspended", True),
        ("approved", "under_review", True), ("suspended", "under_review", True),
        ("rejected", "under_review", True),
        ("suspended", "approved", False),       # back through review, never in one click
        ("rejected", "approved", False), ("draft", "approved", False), ("draft", "suspended", False),
        ("approved", "approved", False), ("under_review", "bogus", False),
    ])
    def test_status_moves(self, current, target, ok):
        assert (schema.transition_error(current, target) is None) is ok


# ── Freshness ────────────────────────────────────────────────────────────

class TestFreshness:
    def test_a_record_nobody_has_checked_is_unverified(self):
        state = freshness.pricing_freshness(rec("kenyaescrow"), TODAY)
        assert state["state"] == freshness.UNVERIFIED and state["verified_on"] is None
        assert "not yet verified" in state["warning"].lower()

    def test_a_dated_check_without_the_review_marked_verified_still_is_not_current(self):
        r = rec("kenyaescrow")
        r["pricing"]["last_verified"] = "2026-11-10"          # a date alone verifies nothing
        assert freshness.pricing_freshness(r, TODAY)["state"] == freshness.UNVERIFIED

    def test_current_then_expired_at_exactly_the_boundary(self):
        r = verified(rec("kenyaescrow"), "2026-11-01")
        r["trust"]["next_review"] = None
        assert freshness.pricing_freshness(r, "2026-11-16")["state"] == freshness.CURRENT
        assert freshness.pricing_freshness(r, "2026-12-01")["state"] == freshness.CURRENT   # day 30
        late = freshness.pricing_freshness(r, "2026-12-02")                                  # day 31
        assert late["state"] == freshness.EXPIRED
        assert "1 Nov 2026" in late["warning"] and "30 days" in late["warning"]
        assert late["label"].startswith("Outdated")

    def test_the_age_limit_is_a_parameter(self):
        r = verified(rec("kenyaescrow"), "2026-11-01")
        r["trust"]["next_review"] = None
        assert freshness.pricing_freshness(r, "2026-11-16", max_age_days=10)["state"] == freshness.EXPIRED
        assert freshness.pricing_freshness(r, "2026-11-16", max_age_days=60)["state"] == freshness.CURRENT

    def test_an_overdue_next_review_expires_pricing_early(self):
        r = verified(rec("kenyaescrow"), "2026-11-01")
        r["trust"]["next_review"] = "2026-11-08"
        state = freshness.pricing_freshness(r, "2026-11-09")
        assert state["state"] == freshness.EXPIRED and "was due on 8 Nov 2026" in state["warning"]

    def test_a_date_in_the_future_is_never_current(self):
        r = verified(rec("kenyaescrow"), "2027-01-01")
        assert freshness.pricing_freshness(r, TODAY)["state"] == freshness.UNVERIFIED

    @pytest.mark.parametrize("bad", ["2026-13-01", "16/11/2026", "2026-11-16T10:00:00", "", 20261116, None, "tomorrow"])
    def test_a_malformed_date_is_unverified(self, bad):
        r = verified(rec("kenyaescrow"))
        r["pricing"]["last_verified"] = bad
        assert freshness.pricing_freshness(r, TODAY)["state"] == freshness.UNVERIFIED

    def test_a_record_is_only_as_current_as_its_least_current_part(self):
        r = verified(rec("kenyaescrow"), "2026-11-10")
        assert freshness.evaluate(r, TODAY)["state"] == freshness.CURRENT
        r["trust"]["last_verified"] = None
        out = freshness.evaluate(r, TODAY)
        assert out["state"] == freshness.UNVERIFIED and out["needs_review"] is True
        assert out["pricing"]["state"] == freshness.CURRENT and out["record"]["state"] == freshness.UNVERIFIED


# ── What a public reader may see ─────────────────────────────────────────

class TestPublicView:
    SECRETS = ("internal_notes", "reviewed_by", "Research input only", "Continuity check",
               "SUSPENDED per", "transcription slip", "approval_blockers")

    def test_no_internal_note_or_reviewer_reaches_a_public_response(self):
        records = [verified(r) if r["id"] == "kenyaescrow" else r for r in seed.records()]
        records[1]["trust"]["internal_notes"] = "SECRET-NOTE-123: call the founder"
        records[1]["trust"]["reviewed_by"] = "admin-uuid-9"
        payloads = [catalogue.public_catalogue(records, TODAY),
                    catalogue.compare_providers(records, TODAY, amount=5000, sort="lowest_fee")]
        payloads += [projection.public_view(r, TODAY) for r in records]
        payloads += [projection.notice_view(r) for r in records] + [projection.legacy_view(r) for r in records]
        for payload in payloads:
            text = json.dumps(payload)
            for secret in self.SECRETS + ("SECRET-NOTE-123", "admin-uuid-9"):
                assert secret not in text, secret

    def test_the_admin_view_does_carry_them(self):
        r = rec("econfirm")
        assert "Research input only" in json.dumps(projection.admin_view(r, TODAY))

    def test_suspended_and_rejected_and_draft_providers_are_not_listed(self):
        records = seed.records()
        target = next(r for r in records if r["id"] == "kelele")
        for status in ("suspended", "rejected", "draft"):
            target["status"] = status
            ids = [p["id"] for p in catalogue.public_catalogue(records, TODAY)["providers"]]
            assert "kelele" not in ids, status
        target["status"] = "approved"
        assert "kelele" in [p["id"] for p in catalogue.public_catalogue(records, TODAY)["providers"]]

    def test_a_provider_that_is_listed_again_only_through_review_comes_back_under_review(self):
        """The seed rejects eConfirm; the only way back is the admin's reinstatement, which
        lands in under_review (never approved) - schema.transition_error."""
        assert schema.transition_error("rejected", "under_review") is None
        assert schema.transition_error("rejected", "approved") is not None

    def test_a_notice_is_given_only_for_an_unlisted_provider_that_has_one(self):
        out = catalogue.public_catalogue(seed.records(), TODAY)
        assert [n["id"] for n in out["notices"]] == ["escrowkenya"]
        assert "different website from Kenya Escrow" in out["notices"][0]["public_notice"]
        assert "fraud" not in out["notices"][0]["public_notice"].lower()      # no accusation without evidence
        records = seed.records()
        records[-1]["public_notice"] = None
        assert catalogue.public_catalogue(records, TODAY)["notices"] == []

    def test_a_provider_is_called_reviewed_only_if_approved_and_current(self):
        r = verified(rec("kenyaescrow"))
        assert projection.public_view(r, TODAY)["recommendable"] is True
        assert projection.public_view(r, TODAY)["review_label"] == "Reviewed by Broka"
        assert projection.public_view(r, "2027-03-01")["recommendable"] is False        # expired
        r["status"] = "under_review"
        assert projection.public_view(r, TODAY)["recommendable"] is False
        assert "not yet verified" in projection.public_view(r, TODAY)["review_label"]

    def test_expired_pricing_carries_the_outdated_warning(self):
        r = verified(rec("kenyaescrow"), "2026-09-01")
        view = projection.public_view(r, TODAY)
        assert view["freshness"]["pricing"]["state"] == "expired"
        assert any("Fees may have changed" in w for w in view["freshness"]["warnings"])

    def test_every_visible_provider_says_how_current_it_is(self):
        for p in catalogue.public_catalogue(seed.records(), TODAY)["providers"]:
            assert p["freshness"]["pricing"]["label"] and p["freshness"]["record"]["label"]
            assert p["freshness"]["pricing"]["state"] in ("current", "expired", "unverified")

    def test_a_legal_entity_that_is_not_confirmed_is_labelled_as_unconfirmed(self):
        view = projection.public_view(rec("lipasafe"), TODAY)
        assert view["identity"]["legal_entity_label"].startswith("Operator named by the provider")
        assert "not yet verified" in view["identity"]["legal_entity_label"]
        assert "not yet confirmed" in projection.public_view(rec("kenyaescrow"), TODAY)["identity"]["legal_entity_label"]

    def test_undocumented_facts_are_listed_for_the_ui(self):
        gaps = projection.public_view(rec("shikilia"), TODAY)["undocumented"]
        for gap in ("maximum_amount", "registration", "kyc", "refund_conditions", "additional_fees",
                    "counterparty_requirements", "account_registration"):
            assert gap in gaps
        assert "minimum_amount" not in gaps

    def test_the_setup_gaps_are_reported_only_where_they_exist(self):
        # Kenya Escrow states every field and both accounts, so it has no setup gap. Kelele does not say
        # whether a buyer needs an account; AminiTrust does not say whether it needs the other person's name.
        assert "counterparty_requirements" not in projection.public_view(rec("kenyaescrow"), TODAY)["undocumented"]
        assert "account_registration" not in projection.public_view(rec("kenyaescrow"), TODAY)["undocumented"]
        assert "account_registration" in projection.public_view(rec("kelele"), TODAY)["undocumented"]
        assert "counterparty_requirements" in projection.public_view(rec("aminitrust"), TODAY)["undocumented"]


class TestWhatIsSaidAboutFees:
    """The wording rules, checked on the records that exercise them. eConfirm, Lipasafe and
    Shikilia are retired from the directory but their records are kept, and they are what
    publishes a commission with an unloaded reserve, "quote required" and "not disclosed"."""

    def test_the_two_phrases_the_owner_specified_are_used_verbatim(self):
        assert projection.fee_summary(rec("lipasafe")) == "Check live quotation in Lipasafe before paying"
        assert projection.fee_summary(rec("shikilia")) == "Fee not publicly specified – confirm before paying"

    def test_the_one_percent_is_never_presented_as_the_total(self):
        summary = projection.fee_summary(rec("econfirm"))
        assert "commission" in summary and "1%" in summary
        assert "payout reserve is charged separately" in summary
        assert "total" not in summary.lower()
        assert "not the total fee" in rec("econfirm")["pricing"]["public_note"]

    def test_a_tiered_summary_does_not_cherry_pick_a_band(self):
        summary = projection.fee_summary(rec("kenyaescrow"))
        assert "11 published bands" in summary and "calculator" in summary
        assert "0.3%" not in summary and "10%" not in summary

    def test_the_new_providers_fees_are_worded_as_published_or_as_unknown(self):
        assert projection.fee_summary(rec("aminitrust")) == "Platform commission 2.5% (published)."
        for pid in ("kelele", "tumalock"):
            # A fee they publish in words but not as a formula the calculator can apply.
            assert projection.fee_summary(rec(pid)) == "Pricing under review – confirm before paying", pid

    def test_limits_read_plainly(self):
        assert projection.limits_summary(rec("kenyaescrow")["conditions"]) == \
            "KSh 50 to KSh 240,000 (the amount the seller receives)"
        for pid in ("kelele", "aminitrust", "tumalock"):
            assert projection.limits_summary(rec(pid)["conditions"]) == "Limits not published", pid
        assert projection.limits_summary(rec("shikilia")["conditions"]).startswith("From KSh 10; maximum not published")
        assert projection.limits_summary(rec("lipasafe")["conditions"]) == "Limits not published"

    def test_requirements_do_not_guess(self):
        def req(pid):
            return projection.public_view(rec(pid), TODAY)["summaries"]["requirements"]
        # A documented "no account" does not imply "no ID checks".
        assert req("kenyaescrow") == "No account required. ID checks not documented."
        assert req("lipasafe") == "Account required; ID checks (KYC) required"
        # Neither documented: said so, not assumed either way.
        assert req("econfirm") == "Not documented; Not documented"
        # The new providers: an account is documented for two, left alone for the third, and no
        # one is recorded as needing - or not needing - an ID check.
        assert req("aminitrust") == "Account required; Not documented"
        assert req("tumalock") == "Account required; Not documented"
        assert req("kelele") == "Not documented; Not documented"

    def test_missing_protection_facts_say_not_documented(self):
        assert projection.release_summary(rec("econfirm")) == projection.NOT_DOCUMENTED
        assert projection.dispute_summary(rec("kenyaescrow")) != projection.NOT_DOCUMENTED   # it has one
        blank = rec("kenyaescrow")
        blank["protection"]["dispute_initiation"] = None
        assert projection.dispute_summary(blank) == projection.NOT_DOCUMENTED


class TestLegacyShape:
    KEYS = {"id", "name", "url", "note", "tagline", "best_for", "pay", "fees", "limits", "start",
            "release", "payout", "dispute", "company"}

    def test_older_app_builds_still_get_every_key_they_read_as_text(self):
        for r in seed.records():
            legacy = projection.legacy_view(r)
            assert self.KEYS <= set(legacy)
            assert all(isinstance(legacy[k], str) for k in self.KEYS)
            assert legacy["url"].startswith("https://")

    def test_no_provider_fee_or_limit_is_invented_for_them(self):
        legacy = {r["id"]: projection.legacy_view(r) for r in seed.records()}
        assert legacy["lipasafe"]["fees"] == "Check live quotation in Lipasafe before paying"
        assert legacy["shikilia"]["fees"] == "Fee not publicly specified – confirm before paying"
        assert legacy["shikilia"]["limits"].startswith("From KSh 10")
        assert "Not the same company as Escrow Kenya (escrowkenya.com)" in legacy["kenyaescrow"]["note"]
        assert legacy["kelele"]["fees"] == "Pricing under review – confirm before paying"
        assert legacy["tumalock"]["limits"] == "Limits not published"

    def test_the_legacy_shape_carries_the_canonical_domain_for_the_apps_check(self):
        for r in seed.records():
            legacy = projection.legacy_view(r)
            assert legacy["canonical_domain"] == r["identity"]["canonical_domain"]
            assert links.is_official_url(legacy["url"], legacy["canonical_domain"]), r["id"]

    def test_a_provider_is_not_called_verified_in_the_legacy_shape_unless_approved(self):
        assert all(projection.legacy_view(r)["verified"] is False for r in seed.records())
        assert projection.legacy_view(verified(rec("kenyaescrow")))["verified"] is True


# ── Comparing ────────────────────────────────────────────────────────────

class TestCompareAndRank:
    def reviewed_pair(self):
        """Kenya Escrow and AminiTrust as an administrator could leave them after a full review.

        SYNTHETIC: AminiTrust's pages do not say whether M-Pesa's own charges are extra
        (absorbs_mpesa_fees is None in the seed), so its estimate has no total and it can never
        be ranked as shipped. Setting that flag here stands in for an administrator having
        confirmed it; it is test data, not a statement about AminiTrust."""
        records = seed.records()
        verified(next(r for r in records if r["id"] == "kenyaescrow"))
        am = verified(next(r for r in records if r["id"] == "aminitrust"))
        am["pricing"]["absorbs_mpesa_fees"] = True
        return records

    def test_the_seed_as_shipped_claims_nothing_about_who_is_cheapest(self):
        out = catalogue.compare_providers(seed.records(), TODAY, amount=5000, sort="lowest_fee")
        assert out["ranking"]["claim_allowed"] is False and out["ranking"]["ranked"] == []
        assert "Not enough comparable" in out["ranking"]["headline"]
        reasons = {n["id"]: n["reason"] for n in out["ranking"]["not_ranked"]}
        assert set(reasons) == {"kenyaescrow", "kelele", "aminitrust", "tumalock"}
        assert all(reasons.values())

    def test_an_undisclosed_fee_is_never_ranked_above_or_below_a_published_one(self):
        records = self.reviewed_pair()
        out = catalogue.compare_providers(records, TODAY, amount=5000, sort="lowest_fee")
        ranked = [r["id"] for r in out["ranking"]["ranked"]]
        assert "kelele" not in ranked and "tumalock" not in ranked      # fees published only as words
        assert set(ranked) == {"aminitrust", "kenyaescrow"}
        not_ranked = {n["id"] for n in out["ranking"]["not_ranked"]}
        assert {"kelele", "tumalock"} <= not_ranked

    def test_with_two_comparable_estimates_the_cheaper_is_named_and_ranked_first(self):
        out = catalogue.compare_providers(self.reviewed_pair(), TODAY, amount=5000, sort="lowest_fee")
        assert out["ranking"]["claim_allowed"] is True
        assert [r["id"] for r in out["ranking"]["ranked"]] == ["aminitrust", "kenyaescrow"]
        assert [p["id"] for p in out["results"]][:2] == ["aminitrust", "kenyaescrow"]
        assert out["ranking"]["ranked"][0]["total_buyer_payment"] == 5000 + 125       # 2.5% of 5,000
        assert out["ranking"]["ranked"][1]["total_buyer_payment"] == 5316              # Kenya Escrow's published bands
        assert "AminiTrust" in out["ranking"]["headline"]

    def test_one_comparable_provider_is_not_a_comparison(self):
        records = seed.records()
        verified(next(r for r in records if r["id"] == "kenyaescrow"))
        out = catalogue.compare_providers(records, TODAY, amount=5000, sort="lowest_fee")   # AminiTrust: no total
        assert out["ranking"]["claim_allowed"] is False

    def test_a_provider_that_is_not_approved_is_never_ranked_even_with_a_complete_estimate(self):
        records = self.reviewed_pair()
        next(r for r in records if r["id"] == "kenyaescrow")["status"] = "under_review"
        out = catalogue.compare_providers(records, TODAY, amount=5000, sort="lowest_fee")
        assert out["ranking"]["claim_allowed"] is False
        assert any("completed BROKA's review" in n["reason"] for n in out["ranking"]["not_ranked"])

    def test_out_of_date_pricing_drops_out_of_the_ranking(self):
        records = self.reviewed_pair()
        out = catalogue.compare_providers(records, "2027-03-01", amount=5000, sort="lowest_fee")
        assert out["ranking"]["claim_allowed"] is False
        assert all("out of date" in n["reason"] for n in out["ranking"]["not_ranked"]
                   if n["id"] in ("aminitrust", "kenyaescrow"))

    def test_a_retired_provider_is_not_ranked_even_if_it_were_approved_and_complete(self):
        """Status decides who is compared. A rejected record that someone had verified is still
        not in the results or the ranking: only listed providers are."""
        records = self.reviewed_pair()
        ec = verified(next(r for r in records if r["id"] == "econfirm"))
        ec["status"] = "rejected"
        ec["pricing"]["payout_fees"][0].update(documented=True, by_destination={
            "phone": {"tiers": [{"min": 100, "max": 500000, "fixed": "10"}]},       # SYNTHETIC test figures
            "till": {"tiers": [{"min": 100, "max": 500000, "fixed": "5"}]}})
        out = catalogue.compare_providers(records, TODAY, amount=5000, payout="phone", sort="lowest_fee")
        assert "econfirm" not in [r["id"] for r in out["results"]]
        assert "econfirm" not in [r["id"] for r in out["ranking"]["ranked"]]
        assert "econfirm" not in json.dumps(out).lower()

    def test_ties_share_a_position_and_neither_is_called_cheaper(self):
        entries = [{"id": i, "name": i.title(), "approved": True,
                    "estimate": {"comparable": True, "total_buyer_payment": 5316, "total_fees": 316}}
                   for i in ("a", "b")]
        ranking = compare.rank_by_fee(entries)
        assert [r["position"] for r in ranking["ranked"]] == [1, 1]
        assert "A and B" in ranking["headline"]

    def test_the_amount_filters_out_providers_that_will_not_take_it(self):
        out = catalogue.compare_providers(seed.records(), TODAY, amount=300000)
        assert {e["id"] for e in out["excluded"]} == {"kenyaescrow"}
        assert [r["id"] for r in out["results"]] == ["aminitrust", "kelele", "tumalock"]   # no limits published
        assert "KSh 240,000" in out["excluded"][0]["reason"]

    def test_order_by_highest_limit_lists_unknown_limits_after_the_known_ones(self):
        out = catalogue.compare_providers(seed.records(), TODAY, sort="highest_limit")
        assert [r["id"] for r in out["results"]] == ["kenyaescrow", "aminitrust", "kelele", "tumalock"]
        assert [r["conditions"]["max_amount"] for r in out["results"]] == [240000, None, None, None]

    def test_lowest_fee_ordering_does_not_imply_a_ranking_when_none_is_allowed(self):
        out = catalogue.compare_providers(seed.records(), TODAY, amount=5000, sort="lowest_fee")
        assert [r["id"] for r in out["results"]] == ["aminitrust", "kelele", "kenyaescrow", "tumalock"]  # alphabetical
        assert out["ranking"]["claim_allowed"] is False

    def test_no_amount_means_no_estimates_and_no_ranking(self):
        out = catalogue.compare_providers(seed.records(), TODAY)
        assert out["ranking"] is None and all("estimate" not in r for r in out["results"])


class TestFilters:
    def run(self, **criteria):
        kept, excluded = compare.filter_providers(catalogue.listed(seed.records()), criteria)
        return [r["id"] for r in kept], {e["id"]: e["reason"] for e in excluded}

    def test_no_account_matches_only_a_documented_no(self):
        kept, why = self.run(no_account=True)
        assert kept == ["kenyaescrow"]
        assert "not documented" in why["kelele"]            # Kelele does not say whether a buyer needs one
        assert why["aminitrust"] == "needs an account" and why["tumalock"] == "needs an account"

    def test_kyc_filters_say_unknown_is_not_a_yes(self):
        # No listed provider has its ID-check rule recorded, so none matches either answer.
        for answer in ("required", "not_required"):
            kept, why = self.run(kyc=answer)
            assert kept == []
            assert all("not documented" in reason for reason in why.values())

    def test_mpesa_support_matches_every_mpesa_method(self):
        assert self.run(payment_method="mpesa")[0] == ["kenyaescrow", "kelele", "aminitrust", "tumalock"]
        assert self.run(payment_method="bank_transfer")[0] == []

    def test_a_category_nobody_documented_matches_nobody(self):
        kept, why = self.run(category="goods")
        assert kept == [] and all("not documented" in r for r in why.values())
        records = catalogue.listed(seed.records())
        next(r for r in records if r["id"] == "kenyaescrow")["conditions"]["categories"] = ["goods", "services"]
        assert [r["id"] for r in compare.filter_providers(records, {"category": "goods"})[0]] == ["kenyaescrow"]
        assert compare.filter_providers(records, {"category": "vehicles"})[0] == []

    def test_dispute_and_refund_filters_need_the_fact_to_be_written_down(self):
        assert self.run(documented_disputes=True)[0] == ["kenyaescrow", "kelele", "aminitrust", "tumalock"]
        assert self.run(documented_refunds=True)[0] == ["aminitrust"]      # the only one that states a refund rule

    def test_filters_combine(self):
        assert self.run(no_account=True, payment_method="mpesa")[0] == ["kenyaescrow"]
        assert self.run(no_account=True, kyc="required")[0] == []


# ── Disclosures ──────────────────────────────────────────────────────────

class TestDisclosures:
    OWNER_TEXT = (
        "Broka does not operate these escrow services and does not hold, receive or release your "
        "money. The services are provided independently by their respective operators. Broka does "
        "not guarantee their performance or independently control their funds. Review the "
        "provider's current fees, conditions, refund policy and dispute procedures before paying.")

    def test_the_required_notice_is_the_owners_wording_exactly(self):
        assert disclosures.MAIN == self.OWNER_TEXT

    def test_every_public_response_carries_it(self):
        assert catalogue.public_catalogue(seed.records(), TODAY)["disclosures"]["main"] == self.OWNER_TEXT
        assert catalogue.compare_providers(seed.records(), TODAY)["disclosures"]["main"] == self.OWNER_TEXT

    def test_the_other_required_explanations_are_there(self):
        text = " ".join(disclosures.POINTS)
        for phrase in ("own terms and privacy policy", "separate agreement", "provider's own rules",
                       "cannot guarantee that a dispute will end in a refund",
                       "official website yourself", "exact approved https"):
            assert phrase in text, phrase

    def test_the_relationship_section_says_broka_is_an_independent_referrer(self):
        text = " ".join(disclosures.RELATIONSHIP)
        assert "not a party" in text and "cannot recover money" in text and "not a recommendation" in text

    def test_the_incident_advice_does_not_promise_recovery(self):
        assert "cannot promise to recover money" in disclosures.INCIDENT_LIMIT
        assert not any("recover your" in s.lower() for s in disclosures.INCIDENT_STEPS)


# ── Words BROKA must not use without a documented process ────────────────

BANNED = (r"\bguaranteed\b", r"\bfully safe\b", r"\b100% safe\b", r"\bbroka[- ]approved\b",
          r"\brisk[- ]free\b", r"\bcompletely safe\b", r"\bsafest\b")


def test_no_user_facing_text_uses_a_claim_broka_has_not_earned():
    import re
    texts = [json.dumps(catalogue.public_catalogue(seed.records(), TODAY)),
             json.dumps(catalogue.compare_providers(seed.records(), TODAY, amount=5000)),
             json.dumps([projection.legacy_view(r) for r in seed.records()]),
             json.dumps(disclosures.as_dict())]
    for text in texts:
        for pattern in BANNED:
            assert not re.search(pattern, text, re.I), pattern
