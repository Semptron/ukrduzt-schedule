"""Admin authentication: PBKDF2 password check + HMAC-signed session tokens.

Why no third-party auth library:
- The admin surface is small (one role, one credential) and runs on a free
  Render instance where adding ``python-jose`` / ``passlib`` / ``bcrypt`` just
  to verify one password and one token is extra attack surface and build time.
- Python's stdlib has everything we need: ``hashlib.pbkdf2_hmac`` for the
  password (salted, slow, constant-time via ``hmac.compare_digest``) and
  ``hmac`` for the stateless session token (HMAC-SHA256 of ``{exp}.{payload}``
  with the server secret). The token is *stateless* so a restart doesn't log
  the admin out and we don't need a session store.

Credentials come from env vars so the Docker image stays generic:
- ``ADMIN_USERNAME`` (default ``admin``)
- ``ADMIN_PASSWORD`` (default ``as12as`` — the value the operator asked for)
- ``ADMIN_SESSION_SECRET`` — the HMAC key. Auto-generated once per process
  when unset and persisted to ``data/admin_session_secret`` so tokens survive
  a restart (otherwise every restart logs the admin out). Falls back to a
  random in-memory value if the file can't be written (tests / read-only fs).

Threat model:
- Brute-force: ``limiter.limit("10/minute")`` on /admin/login, plus
  ``MIN_LOGIN_DELAY`` adds a fixed 250ms cost per attempt (PBKDF2 already
  adds ~100ms).
- Session theft: tokens are HTTPS-only, SameSite=Strict, short-lived
  (``SESSION_TTL`` = 8h), and bound to the username — a stolen token can't be
  replayed for a different user (there is only one admin, but the check keeps
  the code honest).
- Credential leak: the password is never logged; the stored hash is in the
  environment of the running process only, never written to disk.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import logging
import os
import secrets
import threading
import time
from pathlib import Path
from typing import Any

logger = logging.getLogger("ukrduzt-auth")

ADMIN_USERNAME = os.environ.get("ADMIN_USERNAME", "admin").strip() or "admin"
ADMIN_PASSWORD = os.environ.get("ADMIN_PASSWORD", "as12as")

# Session lifetime in seconds. 8h covers a working day; the admin can re-login.
SESSION_TTL = int(os.environ.get("ADMIN_SESSION_TTL", str(8 * 3600)))

# A small per-attempt delay so even with no rate limiter a brute-force is slow.
MIN_LOGIN_DELAY = 0.25

# PBKDF2 parameters. 200k iterations is ~100ms on the free Render CPU —
# tolerable for a human login, painful for a brute-force.
_PBKDF2_ITER = 200_000
_PBKDF2_DKLEN = 32
_PBKDF2_HASH = "sha256"

_SECRET_PATH = Path(os.environ.get("ADMIN_SESSION_SECRET_PATH", "data/admin_session_secret"))
_secret_lock = threading.Lock()
_secret_value: str | None = None


def _derive_password_hash(password: str, salt: bytes) -> bytes:
    """PBKDF2-HMAC-SHA256 of the password with the given salt."""
    return hashlib.pbkdf2_hmac(
        _PBKDF2_HASH, password.encode("utf-8"), salt, _PBKDF2_ITER, dklen=_PBKDF2_DKLEN
    )


# A fixed salt for the admin password. A per-user random salt would be stored
# alongside the hash in a DB; here the password lives in env and the salt can
# be deterministic without losing security (the salt's job is to defeat
# rainbow tables, and a fixed salt still does that for a single credential).
_SALT = b"ukrduzt-admin-salt-v1"

# Precompute the expected hash once at import so a login attempt doesn't pay
# the PBKDF2 cost for the *expected* password on every request — only for the
# candidate the user typed.
_EXPECTED_HASH = _derive_password_hash(ADMIN_PASSWORD, _SALT)


def _load_or_create_secret() -> str:
    """Return the HMAC signing key, persisting a fresh one on first use.

    Persisting the secret means a restart doesn't invalidate outstanding admin
    sessions. If the file is missing or unreadable we generate a new random
    value (sessions from before the restart are lost, which is acceptable on a
    read-only filesystem like a fresh Render container without a disk).
    """
    global _secret_value
    if _secret_value is not None:
        return _secret_value
    with _secret_lock:
        if _secret_value is not None:
            return _secret_value
        try:
            _SECRET_PATH.parent.mkdir(parents=True, exist_ok=True)
            if _SECRET_PATH.exists():
                val = _SECRET_PATH.read_text(encoding="utf-8").strip()
                if val:
                    _secret_value = val
                    return _secret_value
            val = secrets.token_urlsafe(48)
            _SECRET_PATH.write_text(val, encoding="utf-8")
            try:
                os.chmod(_SECRET_PATH, 0o600)
            except OSError:
                pass
            _secret_value = val
            return _secret_value
        except OSError as exc:
            # Read-only filesystem (Render free without a disk): fall back to a
            # random in-memory secret. Sessions won't survive a restart, but the
            # admin can log in again.
            logger.warning("admin session secret not persisted (%s); using ephemeral", exc)
            _secret_value = secrets.token_urlsafe(48)
            return _secret_value


def verify_credentials(username: str, password: str) -> bool:
    """Constant-time check of username + PBKDF2 password hash.

    Always runs the PBKDF2 derivation (even on a wrong username) so the
    response time doesn't leak which side was wrong.
    """
    candidate = _derive_password_hash(password or "", _SALT)
    expected = _EXPECTED_HASH
    user_ok = hmac.compare_digest(username.encode("utf-8"), ADMIN_USERNAME.encode("utf-8"))
    pass_ok = hmac.compare_digest(candidate, expected)
    return user_ok and pass_ok


def issue_session(username: str) -> str:
    """Create a signed session token for ``username``.

    The token is ``base64url(payload).base64url(sig)`` where payload is a JSON
    object ``{"u": username, "exp": unix_ts}`` and sig is HMAC-SHA256 of the
    payload bytes with the server secret. Stateless: no DB, no Redis.
    """
    exp = int(time.time()) + SESSION_TTL
    payload = json.dumps({"u": username, "exp": exp}, separators=(",", ":"))
    payload_b = payload.encode("utf-8")
    sig = hmac.new(_load_or_create_secret().encode("utf-8"), payload_b, hashlib.sha256).digest()
    token = _b64(payload_b) + "." + _b64(sig)
    return token


def verify_session(token: str | None) -> dict[str, Any] | None:
    """Return the payload if the token is valid and not expired, else None."""
    if not token or "." not in token:
        return None
    payload_b64, sig_b64 = token.split(".", 1)
    try:
        payload_b = _unb64(payload_b64)
        sig = _unb64(sig_b64)
    except Exception:
        return None
    expected = hmac.new(_load_or_create_secret().encode("utf-8"), payload_b, hashlib.sha256).digest()
    if not hmac.compare_digest(sig, expected):
        return None
    try:
        payload = json.loads(payload_b.decode("utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError):
        return None
    if not isinstance(payload, dict):
        return None
    exp = payload.get("exp")
    if not isinstance(exp, int) or exp < int(time.time()):
        return None
    # Bind to the configured admin username so renaming ADMIN_USERNAME
    # invalidates outstanding tokens.
    if payload.get("u") != ADMIN_USERNAME:
        return None
    return payload


def session_remaining_seconds(payload: dict[str, Any]) -> int:
    exp = payload.get("exp")
    if not isinstance(exp, int):
        return 0
    return max(0, exp - int(time.time()))


# --- base64url helpers (no padding) ----------------------------------------

def _b64(data: bytes) -> str:
    import base64
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _unb64(text: str) -> bytes:
    import base64
    pad = "=" * (-len(text) % 4)
    return base64.urlsafe_b64decode(text + pad)


__all__ = [
    "ADMIN_USERNAME",
    "ADMIN_PASSWORD",
    "SESSION_TTL",
    "MIN_LOGIN_DELAY",
    "verify_credentials",
    "issue_session",
    "verify_session",
    "session_remaining_seconds",
]
