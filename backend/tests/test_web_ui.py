from web_ui import ADMIN_HTML, PUBLIC_HOME_HTML, SCHEDULE_HTML


def test_public_home_does_not_expose_admin_entry():
    assert 'href="/admin"' not in PUBLIC_HOME_HTML
    assert 'UkrDUZT' in PUBLIC_HOME_HTML
    assert 'id="group"' in PUBLIC_HOME_HTML


def test_admin_page_is_marked_private_for_search_engines():
    assert 'name="robots" content="noindex,nofollow,noarchive"' in ADMIN_HTML
    assert 'id="pass" type="password"' in ADMIN_HTML
    assert '/admin/api/session' in ADMIN_HTML


def test_schedule_escapes_fields_and_restricts_meeting_links():
    assert "esc(x.subject||'Предмет не вказано')" in SCHEDULE_HTML
    assert "esc(x.date||'')" in SCHEDULE_HTML
    assert "/^https?:\\/\\//i.test(x.meeting_url||'')" in SCHEDULE_HTML
    assert 'rel="noopener noreferrer"' in SCHEDULE_HTML


def test_public_pages_include_teacher_directory_and_installable_app():
    from web_ui import MANIFEST, SERVICE_WORKER, TEACHERS_HTML, TEACHER_HTML

    assert 'href="/teachers"' in PUBLIC_HOME_HTML
    assert 'id="group"' in PUBLIC_HOME_HTML
    assert 'href="/teacher?name=' in TEACHERS_HTML
    assert '/api/v1/schedule?teacher=' in TEACHER_HTML
    assert MANIFEST["display"] == "standalone"
    assert {icon["sizes"] for icon in MANIFEST["icons"] if "sizes" in icon} >= {"192x192", "512x512"}
    assert "/icon-192.png" in SERVICE_WORKER


def test_admin_entry_is_not_linked_from_public_pages():
    from web_ui import TEACHERS_HTML, TEACHER_HTML

    for page in (PUBLIC_HOME_HTML, SCHEDULE_HTML, TEACHERS_HTML, TEACHER_HTML):
        assert 'href="/admin"' not in page
