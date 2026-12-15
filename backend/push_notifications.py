"""Best-effort Web Push delivery for timetable changes."""
from __future__ import annotations

import json
import logging
from urllib.parse import quote
from typing import Any

from database import delete_push_subscription

logger = logging.getLogger("ukrduzt-backend.push")


def send_group_push(
    group_name: str,
    changes: list[dict[str, Any]],
    subscriptions: list[dict[str, Any]],
    vapid_private_key: str,
    vapid_claims_email: str,
) -> dict[str, int]:
    """Send one compact notification per subscription; prune expired endpoints."""
    try:
        from pywebpush import WebPushException, webpush
    except ImportError:
        logger.error("pywebpush is not installed; cannot deliver notifications")
        return {"sent": 0, "failed": len(subscriptions)}

    added = sum(1 for item in changes if item["action"] == "added")
    removed = sum(1 for item in changes if item["action"] == "removed")
    updated = sum(1 for item in changes if item["action"] == "updated")
    parts = []
    if added:
        parts.append(f"додано: {added}")
    if updated:
        parts.append(f"змінено: {updated}")
    if removed:
        parts.append(f"скасовано: {removed}")
    payload = json.dumps({
        "title": f"Зміни розкладу · {group_name}",
        "body": ", ".join(parts) or f"Оновлено занять: {len(changes)}",
        "url": "/schedule?group=" + quote(group_name),
        "tag": "schedule-" + group_name,
        "count": len(changes),
    }, ensure_ascii=False)

    sent = failed = 0
    for row in subscriptions:
        try:
            webpush(
                subscription_info=json.loads(row["subscription_json"]),
                data=payload,
                vapid_private_key=vapid_private_key,
                vapid_claims={"sub": vapid_claims_email},
                ttl=3600,
            )
            sent += 1
        except WebPushException as exc:
            failed += 1
            status = getattr(getattr(exc, "response", None), "status_code", None)
            if status in (404, 410):
                delete_push_subscription(row["endpoint"])
            logger.warning("Push delivery failed for group %s (HTTP %s)", group_name, status)
        except Exception:
            failed += 1
            logger.exception("Unexpected push delivery failure for group %s", group_name)
    logger.info("Push dispatch for %s: sent=%s failed=%s", group_name, sent, failed)
    return {"sent": sent, "failed": failed}
