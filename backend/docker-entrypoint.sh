#!/bin/sh
# Render entrypoint: fix disk ownership, then drop to the non-root `app` user.
#
# WHY THIS EXISTS
# The Dockerfile runs the container as a non-root user `app` (uid 10001).
# On Render, the persistent disk mounted at /app/data is owned by root by
# default. The `app` user cannot create /app/data or write the SQLite DB
# there, so the container would crash on first boot with PermissionError.
#
# This entrypoint runs as root (USER is intentionally NOT set in the
# Dockerfile; the entrypoint drops privileges itself), chowns the disk to
# the app user, then execs uvicorn as that user via runuser.
#
# `runuser` ships in util-linux, which is part of debian:slim base — no
# extra package needed.
set -e

DISK_DIR="/app/data"
APP_UID="10001"
APP_GID="10001"

# Ensure the mount point exists (Render mounts the disk on top, so it will,
# but be defensive in case the disk is absent — e.g. local docker run).
mkdir -p "$DISK_DIR"
mkdir -p /app/downloads

# Chown the persistent disk + downloads to the non-root user. -R is fine:
# the disk is small (a few MB of SQLite), and this only runs at boot.
chown -R "$APP_UID:$APP_GID" "$DISK_DIR" /app/downloads

# Drop privileges and exec uvicorn. exec replaces the shell, so signals
# (SIGTERM from Render on shutdown) reach uvicorn directly.
exec runuser -u "#$APP_UID" --g "#$APP_GID" -- \
    uvicorn main:app --host 0.0.0.0 --port 8000 --workers 1
