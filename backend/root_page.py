"""The public landing page at GET /.

Two representations of the same data:
- ``render_json()`` — an enriched service descriptor for curl / API clients /
  uptime bots: live stats (lessons, groups, teachers), last-sync state, server
  time, and the public endpoint list. Status is "smart": ok / degraded / error
  based on sync freshness, so a bot can alert on stale data, not just 5xx.
- ``render_html()`` — a responsive, self-contained landing page for humans who
  type the URL into a browser (a student scanning a QR code, a lecturer
  checking if the service is up). No admin link — the admin panel is reached
  only by people who already know its URL.

Content negotiation: the root endpoint inspects ``Accept`` and serves HTML to
browsers, JSON to everything else. Both share one data builder so they never
disagree about the service state.

Privacy: the page never exposes device ids, IP hashes, or any per-student
data — those live behind admin auth in the /api/v1/admin/analytics routes.
"""

from __future__ import annotations

from typing import Any


def _humanize_age(seconds_ago: float | None) -> str:
    """Turn "completed 123s ago" into "2 хв тому" / "щойно" / "годину тому".

    None → "невідомо" (before the first sync completes). Coarse is fine here —
    this is a glanceable badge, not a stopwatch.
    """
    if seconds_ago is None:
        return "невідомо"
    if seconds_ago < 30:
        return "щойно"
    if seconds_ago < 90:
        return "хвилину тому"
    mins = int(round(seconds_ago / 60))
    if mins < 60:
        return f"{mins} хв тому"
    hours = int(round(mins / 60))
    if hours < 24:
        return f"{hours} год тому"
    days = int(round(hours / 24))
    return f"{days} дн тому"


def compute_status(sync_error: str | None, last_sync_at: str | None,
                   sync_interval: int, now_iso: str | None) -> dict[str, Any]:
    """Smart three-level health from sync freshness.

    - ``error``    — last sync raised (``sync_error`` set).
    - ``degraded`` — last sync was > 2× the interval ago (stale data, but API
                     is up; likely Render free spun down and missed a cycle).
    - ``ok``       — sync fresh and clean.
    - ``booting``  — never synced yet (``last_sync_at`` is None) — distinct
                     from error so a boot check isn't mistaken for a fault.

    Returns the status string plus a human label + the seconds-since-sync for
    the badge. Caller passes ``now_iso`` so tests can freeze the clock.
    """
    from datetime import datetime

    if last_sync_at is None:
        return {"status": "booting", "label": "запуск", "seconds_ago": None}
    if sync_error:
        return {"status": "error", "label": "помилка sync", "seconds_ago": None}
    # Parse the Kyiv ISO timestamp; tolerate a missing timezone (defensive).
    try:
        last = datetime.fromisoformat(last_sync_at)
        now = datetime.fromisoformat(now_iso) if now_iso else kyiv_now()
        if last.tzinfo is None or now.tzinfo is None:
            # Fall back to naive diff if either side is naive.
            last = last.replace(tzinfo=None)
            now = now.replace(tzinfo=None)
        age = (now - last).total_seconds()
    except Exception:
        return {"status": "ok", "label": "працює", "seconds_ago": None}
    if age > sync_interval * 2:
        return {"status": "degraded", "label": "дані несвіжі",
                "seconds_ago": age}
    return {"status": "ok", "label": "працює", "seconds_ago": age}


def build_payload(stats: dict[str, Any] | None, sync_error: str | None,
                  last_sync_at: str | None, last_sync_stats: dict | None,
                  sync_in_progress: bool, sync_interval: int,
                  server_time_iso: str) -> dict[str, Any]:
    """Assemble the service descriptor shared by the JSON and HTML views.

    Kept free of any admin / analytics internals — this is public. Stats come
    from the existing /api/v1/stats computation; sync state from main's globals.
    """
    health = compute_status(sync_error, last_sync_at, sync_interval, server_time_iso)
    return {
        "service": "ukrduzt-schedule",
        "status": health["status"],
        "status_label": health["label"],
        "last_sync_ago": _humanize_age(health["seconds_ago"]),
        "server_time": server_time_iso,
        "api_version": "v1",
        "sync": {
            "in_progress": sync_in_progress,
            "interval_seconds": sync_interval,
            "last_at": last_sync_at,
            "last_error": sync_error,
            "last_stats": last_sync_stats,
        },
        "stats": {
            "lessons": (stats or {}).get("lessons", 0),
            "groups": (stats or {}).get("groups", 0),
            "teachers": (stats or {}).get("teachers", 0),
            "with_room": (stats or {}).get("with_room", 0),
            "teacher_coverage": (stats or {}).get("teacher_coverage", 0.0),
        },
        "endpoints": [
            {"method": "GET", "path": "/api/v1/schedule",
             "desc": "Розклад на дату для групи чи викладача"},
            {"method": "GET", "path": "/api/v1/groups", "desc": "Список усіх груп"},
            {"method": "GET", "path": "/api/v1/teachers", "desc": "Список викладачів"},
            {"method": "GET", "path": "/api/v1/bells", "desc": "Розклад дзвоників"},
            {"method": "GET", "path": "/api/v1/stats", "desc": "Статистика розкладу"},
            {"method": "GET", "path": "/api/v1/changes", "desc": "Журнал змін синхронізації"},
            {"method": "GET", "path": "/api/v1/widget/{group}",
             "desc": "Наступна пара для віджета головного екрана"},
            {"method": "GET", "path": "/api/v1/schedule.ics",
             "desc": "Підписка на календар (Apple/Google Calendar)"},
            {"method": "GET", "path": "/api/v1/version", "desc": "Версія API та стан"},
            {"method": "GET", "path": "/health", "desc": "Healthcheck (для моніторингу)"},
            {"method": "GET", "path": "/ping",
             "desc": "Найлегший keep-alive (без БД, без sync)"},
        ],
    }


# Status → CSS colour + emoji for the badge on the HTML page.
_STATUS_STYLE = {
    "ok": ("#22c55e", "●"),
    "degraded": ("#f59e0b", "◐"),
    "error": ("#ef4444", "✕"),
    "booting": ("#3b82f6", "◌"),
}


def render_html(payload: dict[str, Any]) -> str:
    """The human landing page: responsive, self-contained, no admin link.

    Inline CSS + JS so it's one file; no external fonts/scripts (privacy +
    Render-free resilience — works even if a CDN is down). Ukrainian copy
    because that's the audience. Phone-first: the hero, stats, and CTA buttons
    stack and scale with clamp(); tables wrap in overflow-x containers.
    """
    st = payload["status"]
    color, glyph = _STATUS_STYLE.get(st, ("#6b7280", "●"))
    stats = payload["stats"]
    sync = payload["sync"]
    endpoints = payload["endpoints"]
    return f"""<!DOCTYPE html>
<html lang="uk">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>UkrDUZT Schedule — розклад занять</title>
<meta name="description" content="Розклад занять Українського державного університету залізничного транспорту. API, віджет, підписка на календар.">
<style>
  *,*::before,*::after{{box-sizing:border-box;margin:0;padding:0}}
  :root{{
    --bg:#0f172a;--card:#1e293b;--card2:#273449;--text:#e2e8f0;
    --muted:#94a3b8;--accent:#3b82f6;--accent2:#60a5fa;--border:#334155;
  }}
  html{{-webkit-text-size-adjust:100%}}
  body{{
    background:linear-gradient(180deg,#0f172a 0%,#1e293b 100%);
    color:var(--text);font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",
      Roboto,Oxygen,Ubuntu,Cantarell,"Helvetica Neue",sans-serif;
    min-height:100vh;line-height:1.6;
  }}
  .wrap{{max-width:920px;margin:0 auto;padding:clamp(16px,4vw,40px)}}
  .hero{{text-align:center;padding:clamp(24px,6vw,48px) 0 clamp(16px,4vw,32px)}}
  .hero h1{{
    font-size:clamp(1.75rem,5vw,2.75rem);font-weight:800;letter-spacing:-0.02em;
    background:linear-gradient(135deg,var(--accent2),#a78bfa);
    -webkit-background-clip:text;background-clip:text;-webkit-text-fill-color:transparent;
  }}
  .hero p{{color:var(--muted);font-size:clamp(0.95rem,2.5vw,1.1rem);
    max-width:560px;margin:12px auto 0}}
  .badge{{
    display:inline-flex;align-items:center;gap:8px;margin-top:20px;
    padding:8px 16px;background:var(--card);border:1px solid var(--border);
    border-radius:999px;font-size:0.9rem;font-weight:500;
  }}
  .badge .dot{{color:{color};font-size:1.1em;line-height:1}}
  .badge .label{{color:{color};font-weight:600}}
  .badge .ago{{color:var(--muted);font-size:0.85rem}}
  .stats{{
    display:grid;grid-template-columns:repeat(auto-fit,minmax(140px,1fr));
    gap:12px;margin:clamp(20px,5vw,32px) 0;
  }}
  .stat{{
    background:var(--card);border:1px solid var(--border);border-radius:14px;
    padding:18px 16px;text-align:center;
  }}
  .stat .v{{font-size:clamp(1.5rem,5vw,2rem);font-weight:700;color:var(--accent2)}}
  .stat .l{{color:var(--muted);font-size:0.85rem;margin-top:4px;text-transform:lowercase}}
  .cta{{display:flex;flex-wrap:wrap;gap:12px;justify-content:center;margin:24px 0}}
  .cta a{{
    flex:1 1 200px;max-width:280px;text-align:center;text-decoration:none;
    padding:14px 20px;border-radius:12px;font-weight:600;font-size:1rem;
    transition:transform .15s,background .15s;
  }}
  .cta a:hover{{transform:translateY(-1px)}}
  .cta .primary{{background:var(--accent);color:#fff}}
  .cta .primary:hover{{background:var(--accent2)}}
  .cta .secondary{{background:var(--card2);color:var(--text);border:1px solid var(--border)}}
  .cta .secondary:hover{{background:var(--card)}}
  .card{{
    background:var(--card);border:1px solid var(--border);border-radius:14px;
    padding:clamp(16px,4vw,24px);margin-bottom:20px;
  }}
  .card h2{{font-size:1.15rem;margin-bottom:14px;color:var(--text)}}
  .tbl-wrap{{overflow-x:auto;-webkit-overflow-scrolling:touch}}
  table{{width:100%;border-collapse:collapse;font-size:0.9rem}}
  th,td{{text-align:left;padding:10px 12px;border-bottom:1px solid var(--border)}}
  th{{color:var(--muted);font-weight:500;font-size:0.8rem;
    text-transform:uppercase;letter-spacing:0.03em}}
  td code{{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;
    color:var(--accent2);font-size:0.85rem}}
  .mono{{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:0.85rem}}
  details{{margin-top:16px}}
  details summary{{
    cursor:pointer;color:var(--muted);font-size:0.85rem;padding:6px 0;
    list-style:none;
  }}
  details summary::-webkit-details-marker{{display:none}}
  details summary::before{{content:"▸ ";color:var(--muted)}}
  details[open] summary::before{{content:"▾ "}}
  details pre{{
    background:#0c1322;border:1px solid var(--border);border-radius:8px;
    padding:14px;overflow-x:auto;font-size:0.8rem;margin-top:10px;
    font-family:ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--text);
  }}
  .foot{{text-align:center;color:var(--muted);font-size:0.8rem;
    padding:24px 0;border-top:1px solid var(--border);margin-top:32px}}
  .foot a{{color:var(--muted);text-decoration:none}}
  .foot a:hover{{color:var(--accent2)}}
  @media (max-width:560px){{
    th,td{{padding:8px 6px;font-size:0.82rem}}
    .cta a{{flex:1 1 100%}}
  }}
</style>
</head>
<body>
<div class="wrap">
  <header class="hero">
    <h1>UkrDUZT Schedule</h1>
    <p>Розклад занять Українського державного університету залізничного транспорту — для студентів, викладачів та додатків.</p>
    <div class="badge">
      <span class="dot">{glyph}</span>
      <span class="label">{_esc(payload["status_label"])}</span>
      <span class="ago">· оновлено {_esc(payload["last_sync_ago"])}</span>
    </div>
  </header>

  <section class="stats">
    <div class="stat"><div class="v">{stats["lessons"]}</div><div class="l">пар</div></div>
    <div class="stat"><div class="v">{stats["groups"]}</div><div class="l">груп</div></div>
    <div class="stat"><div class="v">{stats["teachers"]}</div><div class="l">викладачів</div></div>
    <div class="stat"><div class="v">{int(round(stats["teacher_coverage"]*100))}%</div><div class="l">покриття</div></div>
  </section>

  <nav class="cta">
    <a class="primary" href="/api/v1/schedule.ics">📅 Підписатись на календар</a>
    <a class="secondary" href="/docs">📘 Документація API</a>
  </nav>

  <section class="card">
    <h2>Публічні endpoints</h2>
    <div class="tbl-wrap"><table>
      <thead><tr><th>Метод</th><th>Шлях</th><th>Призначення</th></tr></thead>
      <tbody>
        {"".join(f'<tr><td><span class="mono">{_esc(e["method"])}</span></td>'
                 f'<td><code>{_esc(e["path"])}</code></td>'
                 f'<td>{_esc(e["desc"])}</td></tr>' for e in endpoints)}
      </tbody>
    </table></div>
    <details>
      <summary>JSON відповідь (для curl / додатків)</summary>
      <pre>{_esc(_json_pretty(payload))}</pre>
    </details>
  </section>

  <section class="card">
    <h2>Стан синхронізації</h2>
    <div class="tbl-wrap"><table>
      <tbody>
        <tr><th>Поточний час (Kyiv)</th><td class="mono">{_esc(payload["server_time"])}</td></tr>
        <tr><th>Інтервал sync</th><td class="mono">{sync["interval_seconds"]}с</td></tr>
        <tr><th>Виконується зараз</th><td>{"так" if sync["in_progress"] else "ні"}</td></tr>
        <tr><th>Останній sync</th><td class="mono">{_esc(sync["last_at"] or "ще не виконувався")}</td></tr>
        {f'<tr><th>Помилка</th><td class="mono" style="color:#ef4444">{_esc(sync["last_error"])}</td></tr>' if sync["last_error"] else ""}
      </tbody>
    </table></div>
  </section>

  <footer class="foot">
    Сервіс працює на FastAPI · час у Europe/Kyiv · <a href="/health">health</a> · <a href="/version">версія</a>
  </footer>
</div>
</body>
</html>"""


def _esc(text: str) -> str:
    """HTML-escape for safe interpolation into the page."""
    return (str(text)
            .replace("&", "&amp;")
            .replace("<", "&lt;")
            .replace(">", "&gt;")
            .replace('"', "&quot;"))


def _json_pretty(payload: dict) -> str:
    import json
    return json.dumps(payload, ensure_ascii=False, indent=2)
