"""FastAPI route enumeration that works across Starlette/FastAPI versions.

FastAPI 0.163 wraps `include_router` results in lazy `_IncludedRouter` objects
whose `effective_candidates()` yield `_EffectiveRouteContext` items carrying
the full prefixed `.path`, `.methods` and `.dependant`. Plain `APIRoute`
entries may still sit directly in `app.router.routes`.
"""
from __future__ import annotations

from typing import Iterator


def iter_http_routes(app_or_router) -> Iterator[tuple[str, set[str], object, object]]:
    """Yield `(path, methods, dependant, endpoint)` for every concrete HTTP route."""
    routes = getattr(app_or_router, "routes", None)
    if routes is None:
        routes = getattr(app_or_router.router, "routes", [])
    for r in routes:
        if hasattr(r, "effective_candidates"):
            for cand in r.effective_candidates():
                yield from _walk_candidate(cand)
        else:
            yield from _walk_candidate(r)


def _walk_candidate(c) -> Iterator[tuple[str, set[str], object, object]]:
    path = getattr(c, "path", None)
    methods = getattr(c, "methods", None)
    dependant = getattr(c, "dependant", None)
    endpoint = getattr(c, "endpoint", None)
    if path and methods and dependant is not None:
        yield path, set(methods), dependant, endpoint
        return
    # Nested Starlette Mount or other container
    sub = getattr(c, "routes", None)
    if sub:
        for s in sub:
            yield from _walk_candidate(s)


def dependency_names(dependant) -> set[str]:
    """All dependency callable names (and qualnames) in a route's dependency tree."""
    names: set[str] = set()

    def _collect(deps) -> None:
        for d in deps or []:
            call = getattr(d, "call", None)
            if call is not None:
                names.add(getattr(call, "__name__", ""))
                names.add(getattr(call, "__qualname__", ""))
            _collect(getattr(d, "dependencies", []))

    _collect(getattr(dependant, "dependencies", []))
    return {n for n in names if n}
