import pathlib
import tempfile

import database


def _fresh_db(monkeypatch):
    monkeypatch.setattr(database, "DB_PATH", pathlib.Path(tempfile.mkdtemp()) / "zoom.db")
    database.init_db()


def test_zoom_proposal_requires_review_before_public_visibility(monkeypatch):
    _fresh_db(monkeypatch)
    proposal_id = database.create_zoom_proposal(
        "101-ЛЛГ-з26", "16.12.2026", 2, "https://us02web.zoom.us/j/123456",
        "123456", "pass-123", "Посилання від викладача",
    )
    assert database.list_zoom_proposals(status="approved") == []
    pending = database.list_zoom_proposals(status="pending")
    assert len(pending) == 1
    assert pending[0]["id"] == proposal_id
    assert pending[0]["meeting_password"] == "pass-123"


def test_zoom_proposal_can_be_approved_or_rejected_once(monkeypatch):
    _fresh_db(monkeypatch)
    proposal_id = database.create_zoom_proposal(
        "101-ЛЛГ-з26", "16.12.2026", 2, "https://zoom.us/j/123456"
    )
    assert database.review_zoom_proposal(proposal_id, "approved", "admin") is True
    assert database.review_zoom_proposal(proposal_id, "rejected", "admin") is False
    approved = database.list_zoom_proposals(status="approved")
    assert len(approved) == 1
    assert approved[0]["reviewed_by"] == "admin"


def test_zoom_proposal_delete(monkeypatch):
    _fresh_db(monkeypatch)
    proposal_id = database.create_zoom_proposal(
        "101-ЛЛГ-з26", "16.12.2026", 2, "https://zoom.us/j/123456"
    )
    assert database.delete_zoom_proposal(proposal_id) is True
    assert database.delete_zoom_proposal(proposal_id) is False
