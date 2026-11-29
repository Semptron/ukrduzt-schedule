"""Tests for the structured JSON logging module (json_logging.py).

Covers the public surface that other code relies on:
- ``configure_json_logging`` installs exactly one JSON handler on root and is
  idempotent; LOG_JSON=0 disables it and the caller falls back to basicConfig.
- ``JsonFormatter`` emits one JSON object per line with the stable fields
  (ts, level, logger, msg) and folds extra= fields and exceptions.
- ``request_id_var`` / ``with_request_id`` / ``new_request_id`` thread the id
  through the formatter so a request's lines share an id.

These run as part of the backend test suite on CI (pytest). They do not touch
the FastAPI app, so they don't need the _reset_sync_state fixture.
"""

from __future__ import annotations

import io
import json
import logging

import pytest

import json_logging
from json_logging import (
    JsonFormatter,
    configure_json_logging,
    new_request_id,
    request_id_var,
    with_request_id,
)


@pytest.fixture
def captured_root() -> tuple[io.StringIO, list[logging.Handler]]:
    """Replace root handlers with one StreamHandler writing to a StringIO.

    Returns the buffer and the previous handlers so each test starts from a
    clean slate (the import-time configure_json_logging call in main.py already
    installed a handler; we want a deterministic one for assertions).
    """
    root = logging.getLogger()
    saved = list(root.handlers)
    buf = io.StringIO()
    for h in list(root.handlers):
        root.removeHandler(h)
    handler = logging.StreamHandler(buf)
    handler.setFormatter(JsonFormatter())
    root.addHandler(handler)
    root.setLevel(logging.DEBUG)
    try:
        yield buf, saved
    finally:
        root.removeHandler(handler)
        for h in saved:
            root.addHandler(h)


def _last_json_line(buf: io.StringIO) -> dict:
    line = buf.getvalue().strip().splitlines()[-1]
    return json.loads(line)


def test_formatter_emits_one_json_object_per_line(captured_root):
    logger = logging.getLogger("test.one-line")
    logger.info("hello world")
    buf, _ = captured_root
    lines = buf.getvalue().strip().splitlines()
    assert len(lines) == 1
    payload = json.loads(lines[0])
    assert payload["msg"] == "hello world"
    assert payload["level"] == "INFO"
    assert payload["logger"] == "test.one-line"
    assert "ts" in payload and payload["ts"].endswith("Z")
    # No request_id in this test (contextvar unset).
    assert "request_id" not in payload


def test_formatter_carries_extra_fields(captured_root):
    logger = logging.getLogger("test.extra")
    logger.warning("sync done", extra={"force": True, "group": "101-ЛЛГ-з26"})
    payload = _last_json_line(captured_root[0])
    assert payload["level"] == "WARNING"
    assert payload["extra"] == {"force": True, "group": "101-ЛЛГ-з26"}


def test_formatter_folds_exception(captured_root):
    logger = logging.getLogger("test.exc")
    try:
        raise ValueError("boom")
    except ValueError:
        logger.error("it broke", exc_info=True)
    payload = _last_json_line(captured_root[0])
    assert payload["exception"]["type"] == "ValueError"
    assert payload["exception"]["message"] == "boom"
    assert "traceback" in payload["exception"]
    assert "ValueError" in payload["exception"]["traceback"]


def test_request_id_is_propagated(captured_root):
    logger = logging.getLogger("test.rid")
    with with_request_id("req-abc"):
        logger.info("inside")
    logger.info("outside")
    lines = [json.loads(l) for l in captured_root[0].getvalue().strip().splitlines()]
    inside = next(p for p in lines if p["msg"] == "inside")
    outside = next(p for p in lines if p["msg"] == "outside")
    assert inside["request_id"] == "req-abc"
    assert "request_id" not in outside


def test_with_request_id_resets_after_block():
    with with_request_id("temp"):
        assert request_id_var.get() == "temp"
    assert request_id_var.get() is None


def test_new_request_id_is_unique_and_short():
    ids = {new_request_id() for _ in range(50)}
    assert len(ids) == 50  # collisions are vanishingly unlikely with 12 hex chars
    for rid in ids:
        assert len(rid) == 12
        assert all(c in "0123456789abcdef" for c in rid)


def test_configure_json_logging_idempotent(monkeypatch):
    # Force-enable so configure_json_logging actually runs the install path.
    monkeypatch.setenv("LOG_JSON", "1")
    # Wipe any handlers from the import-time call in main.py so we start clean.
    root = logging.getLogger()
    saved = list(root.handlers)
    for h in list(root.handlers):
        root.removeHandler(h)
    try:
        assert configure_json_logging() is True
        first = list(root.handlers)
        assert len(first) == 1
        assert isinstance(first[0].formatter, JsonFormatter)
        # Second call must not stack another handler.
        assert configure_json_logging() is True
        assert root.handlers == first
    finally:
        for h in list(root.handlers):
            root.removeHandler(h)
        for h in saved:
            root.addHandler(h)


def test_configure_json_logging_disabled(monkeypatch):
    monkeypatch.setenv("LOG_JSON", "0")
    root = logging.getLogger()
    saved = list(root.handlers)
    for h in list(root.handlers):
        root.removeHandler(h)
    try:
        assert configure_json_logging() is False
        # No JSON handler installed when disabled.
        assert not any(isinstance(h.formatter, JsonFormatter) for h in root.handlers)
    finally:
        for h in saved:
            root.addHandler(h)


def test_cyrillic_is_not_escaped(captured_root):
    logger = logging.getLogger("test.cyr")
    logger.info("Синхронізацію завершено: група 101-ЛЛГ-з26")
    line = captured_root[0].getvalue().strip().splitlines()[-1]
    # ensure_ascii=False keeps Cyrillic readable in the raw line.
    assert "Синхронізацію" in line
    payload = json.loads(line)
    assert "101-ЛЛГ-з26" in payload["msg"]
