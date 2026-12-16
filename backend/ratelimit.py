"""Shared slowapi limiter instance.

Kept in its own module so both ``main.py`` and ``admin.py`` can import it
without a circular dependency: ``admin.py`` needs the limiter to decorate
``admin_login`` at definition time (before the router is built), and
``main.py`` needs it to register the SlowAPIMiddleware / exception handler.
"""

from __future__ import annotations

from slowapi import Limiter
from slowapi.util import get_remote_address

# In-memory storage is fine for a single-worker free-tier deploy. The limits
# are per-IP and reset on restart, which is acceptable: the worst case after a
# restart is that an attacker gets one fresh 10/min budget, but PBKDF2 (200k
# iterations, ~100ms per attempt) still caps them at ~600 attempts/hour.
limiter = Limiter(key_func=get_remote_address, storage_uri="memory://")

__all__ = ["limiter"]
