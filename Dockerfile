# syntax=docker/dockerfile:1.7
# Root-level fallback Dockerfile.
#
# This exists so the image still builds if Render (or any other host) ignores
# render.yaml and uses the repository root as both the Docker build context and
# the Dockerfile path. The primary, canonical build path is render.yaml with
# rootDir: backend/ + backend/Dockerfile; this file is the safety net described
# in docs/changes.md #39.
#
# Build context: repository root. The COPY instructions reach into backend/
# explicitly so the runtime image is identical to what backend/Dockerfile
# produces (same uvicorn main:app entrypoint, same ENV/HEALTHCHECK, same
# non-root uid 10001). The root .dockerignore keeps flutter/, docs/, .github/,
# tests/ and caches out of the runtime image.

FROM python:3.13-slim AS builder
WORKDIR /app
ENV PIP_ROOT_USER_ACTION=ignore \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_WARN_SCRIPT_LOCATION=1
COPY backend/requirements.txt .
RUN pip install --no-cache-dir --user -r requirements.txt

FROM python:3.13-slim AS runtime

# tzdata: the parser infers the year of short dates from local Kyiv time.
RUN apt-get update \
 && apt-get install -y --no-install-recommends tzdata \
 && ln -fs /usr/share/zoneinfo/Europe/Kyiv /etc/localtime \
 && echo "Europe/Kyiv" > /etc/timezone \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 10001 --shell /usr/sbin/nologin app

WORKDIR /app

COPY --from=builder --chown=app:app /root/.local /home/app/.local
# Copy the backend sources (not flutter/, docs/, .github/, tests/ — the root
# .dockerignore excludes those from the context, so COPY backend/. only ships
# the runtime Python code).
COPY --chown=app:app backend/ .

RUN mkdir -p /app/data /app/downloads \
 && chown -R app:app /app/data /app/downloads \
 && chmod +x /app/docker-entrypoint.sh

ENV PATH=/home/app/.local/bin:$PATH \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    TZ=Europe/Kyiv \
    PORT=8000

EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD python -c "import os,urllib.request; \
        urllib.request.urlopen('http://127.0.0.1:%s/health' % os.environ.get('PORT','8000')).read()" \
    || exit 1

# Starts as root so it can chown a root-owned Render disk, then drops to `app`.
ENTRYPOINT ["/app/docker-entrypoint.sh"]
