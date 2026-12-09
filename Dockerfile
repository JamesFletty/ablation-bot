# Slim image for Render free (512 MB / 0.1 CPU).
#
# hermes-agent 0.23.4 is not on PyPI, and `pip install` from git is blocked:
# setup.py refuses wheel/sdist builds. Editable installs and `uv sync` are supported.
#
# Option 1 considered: official image `nousresearch/hermes-agent:v0.23.4`
# (Docker Hub, confirmed 2026-11-27). linux/amd64 is ~1.15 GB compressed
# (digest sha256:3bc37fd8546e90fc41fe0d29511b4052840c281617cbcec6093bfe03d86a4ad9),
# same manifest as :stable. Too large for a 512 MB Render free instance
# (full Chromium, s6-overlay, dashboard, /opt/data layout).
#
# Option 2: shallow-clone the v0.23.4 tag and `uv sync --extra telegram --frozen`
# against the release lockfile, the same mechanism this box's working git
# install uses (Python 3.14; every core dependency is marked python_version>="3.14").
# Do not bake secrets into this image.

FROM python:3.14-slim-bookworm

# Do not set HOME=/home/hermes until after the root build steps. Otherwise
# `uv sync` and `hermes --version` create /home/hermes/.hermes (and caches)
# as root, and the runtime user cannot chmod or write them.
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    UV_NO_CONFIG=1 \
    UV_LINK_MODE=copy \
    UV_COMPILE_BYTECODE=1 \
    UV_CACHE_DIR=/tmp/uv-cache \
    XDG_CACHE_HOME=/tmp/cache \
    XDG_RUNTIME_DIR=/tmp/hermes-runtime \
    HERMES_DISABLE_LAZY_INSTALLS=1 \
    MALLOC_ARENA_MAX=2 \
    PATH="/opt/hermes/.venv/bin:/usr/local/bin:${PATH}"

# Pin uv to the version verified on the build box (0.13.9).
# Official image is python:3.14 because hermes-agent's lockfile deps are
# all gated on python_version >= "3.14" (3.13 installs almost nothing).
COPY --from=ghcr.io/astral-sh/uv:0.13.9 /uv /usr/local/bin/uv

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git openssl \
    && useradd --create-home --uid 1000 --shell /bin/bash hermes \
    && rm -rf /var/lib/apt/lists/*

ARG HERMES_REF=v0.23.4
# Holographic memory provider: a Hermes catalog plugin (plugin-catalog/holographic.yaml in
# v0.23.4, tier "community"), not part of the core tree. `hermes plugins install` cannot run in
# this custom image ("packaged PM runtime is missing") and HERMES_DISABLE_LAZY_INSTALLS=1 blocks
# runtime installs, so the exact catalog pin is fetched here. Its only extra dependency is numpy
# (snowballstemmer is already in the Hermes lockfile); numpy is pinned to the lockfile version.
ARG HOLOGRAPHIC_REPO=https://github.com/itpartypattaya/hermes-plugin-holographic.git
ARG HOLOGRAPHIC_SHA=ed73195df846913d34f4aea54335718e56d841fb
RUN git clone --depth 1 --branch "${HERMES_REF}" \
        https://github.com/NousResearch/hermes-agent.git /opt/hermes \
    && git -C /opt/hermes rev-parse HEAD >/opt/hermes/.hermes-commit \
    && git -C /opt/hermes describe --tags --always >/opt/hermes/.hermes-describe \
    && uv sync --extra telegram --frozen --python 3.14 --project /opt/hermes \
    && uv pip install --python /opt/hermes/.venv/bin/python "numpy==2.5.4" \
    && git init -q /tmp/holographic \
    && git -C /tmp/holographic fetch -q --depth 1 "${HOLOGRAPHIC_REPO}" "${HOLOGRAPHIC_SHA}" \
    && git -C /tmp/holographic checkout -q FETCH_HEAD \
    && test "$(git -C /tmp/holographic rev-parse HEAD)" = "${HOLOGRAPHIC_SHA}" \
    && rm -rf /tmp/holographic/.git /tmp/holographic/tests /tmp/holographic/tools \
        /tmp/holographic/results /tmp/holographic/docs /tmp/holographic/diagram \
    && mkdir -p /opt/hermes-plugins \
    && mv /tmp/holographic /opt/hermes-plugins/holographic \
    && /opt/hermes/.venv/bin/python /opt/hermes/scripts/write_install_stamp.py \
        --output /opt/hermes/install-stamp.json \
        --commit "$(cat /opt/hermes/.hermes-commit)" \
        --base-version 0.23.4 \
        --display-version 0.23.4 \
        --distance 0 \
        --source docker \
        --distribution docker \
        --update-mechanism external \
    && rm -rf /opt/hermes/.git /root/.cache /root/.local \
        /opt/hermes/.hermes-commit /opt/hermes/.hermes-describe \
    && apt-get purge -y git \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/* \
    && chmod -R a+rX /opt/hermes /opt/hermes-plugins \
    && HOME=/tmp/hermes-build-home HERMES_HOME=/tmp/hermes-build-home/.hermes \
        /opt/hermes/.venv/bin/hermes --version \
    && rm -rf /tmp/hermes-build-home

WORKDIR /app
COPY config.yaml SOUL.md health_proxy.py memory_sync.py entrypoint.sh /app/
RUN chmod 755 /app/entrypoint.sh /app/health_proxy.py /app/memory_sync.py \
    && chown -R hermes:hermes /app

# Runtime data dir must be owned by the non-root user *in the image*.
# Render has no mounted disk, so a root-owned ~/.hermes created during the
# build is what the container gets at boot.
ENV HOME=/home/hermes \
    HERMES_HOME=/home/hermes/.hermes
RUN rm -rf /home/hermes/.cache /home/hermes/.local \
    && mkdir -p /home/hermes/.hermes \
    && chown -R hermes:hermes /home/hermes

USER hermes
WORKDIR /home/hermes
EXPOSE 10000
# Render sets $PORT. The entrypoint binds the health proxy there and runs
# Hermes' webhook server on an internal port. `hermes` comes from
# /opt/hermes/.venv/bin via PATH. HERMES_HOME stays ~/.hermes (not the
# official image's /opt/data).
ENTRYPOINT ["/app/entrypoint.sh"]
