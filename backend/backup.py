from datetime import datetime, timezone

_MIN_DT = datetime.min.replace(tzinfo=timezone.utc)


def _prune_old(client) -> None:
  """Keep only the newest _KEEP objects under _PREFIX; delete the rest."""
  try:
    resp = client.list_objects_v2(Bucket=_S3_BUCKET, Prefix=_PREFIX)
    contents = resp.get("Contents", []) or []
    if len(contents) <= _KEEP:
      return
    contents.sort(key=lambda o: o.get("LastModified") or _MIN_DT)
    for obj in contents[: len(contents) - _KEEP]:
      client.delete_object(Bucket=_S3_BUCKET, Key=obj["Key"])
  except Exception as exc:
    logger.warning("Backup prune failed: %s", exc)


def _latest_key(client) -> str | None:
  """Return the newest object key under _PREFIX, or None if the bucket is empty."""
  resp = client.list_objects_v2(Bucket=_S3_BUCKET, Prefix=_PREFIX)
  contents = resp.get("Contents", []) or []
  if not contents:
    return None
  contents.sort(key=lambda o: o.get("LastModified") or _MIN_DT)
  return contents[-1]["Key"]
