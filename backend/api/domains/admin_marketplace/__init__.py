"""Phase 2 marketplace administration (stores, listings, featured, orders).

Everything here is administration metadata. Store and listing sanctions
live on the store/listing rows under `admin_*` columns, separate from the
owner's own toggles and from the owner's account status. Order actions
never touch an order's status, stock or payment state.
"""
