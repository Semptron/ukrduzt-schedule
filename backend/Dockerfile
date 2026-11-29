# syntax=docker/dockerfile:1.7
# Build context: backend/ (Render: Root Directory = backend).

FROM python:3.12-slim AS builder
WORKDIR /app
<<<<<<< Updated upstream

ARG APP_VERSION=1.0.0
LABEL org.opencontainers.image.title="ukrduzt-schedule-api" \
      org.opencontainers.image.description="UkrDUZT correspondence schedule API" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.source="https://github.com/ukrduzt/ukrduzt-schedule"

=======
>>>>>>> Stashed changes
COPY requirements.txt .
RUN pip install --no-cache-dir --user -r requirements.txt

FROM python:3.12-slim AS runtime

<<<<<<< Updated upstream
=======
# tzdata: the parser infers the year of short dates from local Kyiv time.
>>>>>>> Stashed changes
RUN apt-get update \
 && apt-get install -y --no-install-recommends tzdata \
 && ln -fs /usr/share/zoneinfo/Europe/Kyiv /etc/localtime \
 && echo "Europe/Kyiv" > /etc/timezone \
<<<<<<< Updated upstream
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 10001 --shell /usr/sbin/nologin app
=======
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 10001 --shell /usr/sbin/nologin app
>>>>>>> Stashed changes

WORKDIR /app

COPY --from=builder --chown=app:app /root/.local /home/app/.local
COPY --chown=app:app . .

<<<<<<< Updated upstream
RUN mkdir -p /app/data /app/downloads && chown -R app:app /app/data /app/downloads
=======
RUN mkdir -p /app/data /app/downloads \
 && chown -R app:app /app/data /app/downloads \
 && chmod +x /app/docker-entrypoint.sh
>>>>>>> Stashed changes

ENV PATH=/home/app/.local/bin:$PATH \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    TZ=Europe/Kyiv \
    PORT=8000
<<<<<<< Updated upstream

COPY --chown=app:app docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD curl -fsS "http://127.0.0.1:${PORT:-8000}/health" || exit 1

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
=======

EXPOSE 8000

# Starts as root so it can chown a root-owned Render disk, then drops to `app`.
ENTRYPOINT ["/app/docker-entrypoint.sh"]
>>>>>>> Stashed changes
