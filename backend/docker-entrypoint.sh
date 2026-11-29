#!/bin/sh
set -e

DISK_DIR="/app/data"
APP_UID="10001"
APP_GID="10001"
APP_PORT="${PORT:-8000}"

mkdir -p "$DISK_DIR" /app/downloads
chown -R "$APP_UID:$APP_GID" "$DISK_DIR" /app/downloads

exec runuser -u "#$APP_UID" -g "#$APP_GID" -- \
    uvicorn main:app --host 0.0.0.0 --port "$APP_PORT" --workers 1
