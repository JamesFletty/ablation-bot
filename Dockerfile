# Slim image for Render free (512 MB / 0.1 CPU).
# hermes-agent 0.23.4 is not on PyPI (latest there is 0.19.0), so install from the
# official git tag. Telegram extra pulls python-telegram-bot[webhooks].
# Do not bake secrets into this image.

FROM python:3.13-slim-bookworm

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    HOME=/home/hermes \
    HERMES_HOME=/home/hermes/.hermes \
    MALLOC_ARENA_MAX=2

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git openssl \
        build-essential libffi-dev \
    && useradd --create-home --uid 1000 --shell /bin/bash hermes \
    && rm -rf /var/lib/apt/lists/*

# Pin the exact tag running on the box (commit 8fc037444731, v0.23.4).
RUN python -m pip install --upgrade pip \
    && python -m pip install \
        "hermes-agent[telegram] @ git+https://github.com/NousResearch/hermes-agent.git@v0.23.4" \
    && apt-get purge -y build-essential \
    && apt-get autoremove -y \
    && rm -rf /root/.cache /var/lib/apt/lists/*

WORKDIR /app
COPY config.yaml SOUL.md health_proxy.py entrypoint.sh /app/
RUN chmod 755 /app/entrypoint.sh /app/health_proxy.py \
    && chown -R hermes:hermes /app

USER hermes
WORKDIR /home/hermes
EXPOSE 10000
# Render sets $PORT. The entrypoint binds the health proxy there and runs
# Hermes' webhook server on an internal port.
ENTRYPOINT ["/app/entrypoint.sh"]
