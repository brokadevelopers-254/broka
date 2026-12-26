"""Per-administrator interface preferences.

New table created by init_db()'s create_all(). Stores only presentation
choices owned by the signed-in administrator; platform and security policy
stay in their existing server-owned tables.
"""
from __future__ import annotations

from datetime import datetime

import sqlalchemy as sa

from api.database import Base


class AdminUserPreference(Base):
    __tablename__ = "admin_user_preferences"

    user_id = sa.Column(sa.String(36), sa.ForeignKey("users.id"), primary_key=True)
    density = sa.Column(sa.String(16), nullable=False, default="comfortable")
    reduce_motion = sa.Column(sa.Boolean, nullable=False, default=False)
    show_assistant_prompts = sa.Column(sa.Boolean, nullable=False, default=True)
    updated_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)
