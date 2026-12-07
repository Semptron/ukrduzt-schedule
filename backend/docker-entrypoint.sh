#!/bin/sh
set -e

# Render injects PORT (default 10000); locally the Dockerfile sets 8000.
# --proxy-headers makes the real client IP visible to the rate limiter
# instead of Render's proxy address.
PORT="${PORT:-8000}"
set -- uvicorn main:app --host 0.0.0.0 --port "$PORT" --workers 1 \
    --proxy-headers --forwarded-allow-ips="*"

if [ "$(id -u)" = "0" ]; then
    mkdir -p /app/data /app/downloads
    chown -R app:app /app/data /app/downloads
    exec runuser -u app -- "$@"
fi

exec "$@"
