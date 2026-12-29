"""Provider-specific visual guidance for Zeno (Stage 2).

Exposes a small, provider-agnostic surface over ``engine.py`` so another
provider with verified reference material only needs a new manifest module
registered in ``engine._MANIFESTS`` - never a rewrite of Zeno's chat or AI flow.
"""
from .engine import (
    all_manifests,
    canonical_provider_id,
    clean_guide_context,
    has_deal,
    is_general_escrow_question,
    is_intro_control,
    manifest_for,
    restored_offers,
    run_turn,
    should_handle,
)

__all__ = [
    "all_manifests",
    "canonical_provider_id",
    "clean_guide_context",
    "has_deal",
    "is_general_escrow_question",
    "is_intro_control",
    "manifest_for",
    "restored_offers",
    "run_turn",
    "should_handle",
]
