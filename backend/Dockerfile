# syntax=docker/dockerfile:1.7
# Build context: backend/ (Render: Root Directory = backend).

FROM python:3.13-slim AS builder
WORKDIR /app
ENV PIP_ROOT_USER_ACTION=ignore \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_WARN_SCRIPT_LOCATION=1
COPY requirements.txt .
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
COPY --chown=app:app . .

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
