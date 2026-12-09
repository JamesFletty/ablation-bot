#!/usr/bin/env bash
# Bootstrap ~/.hermes from Render env vars, restore memory from the Azure
# snapshot when configured, and start the webhook gateway behind a tiny
# /health proxy. Never logs secret values.
set -euo pipefail

HERMES_HOME="${HERMES_HOME:-${HOME}/.hermes}"
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
PORT="${PORT:-10000}"
HERMES_INTERNAL_PORT="${HERMES_INTERNAL_PORT:-8081}"
export MALLOC_ARENA_MAX="${MALLOC_ARENA_MAX:-2}"
export PYTHONUNBUFFERED=1
export UV_CACHE_DIR="${UV_CACHE_DIR:-/tmp/uv-cache}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-/tmp/cache}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/hermes-runtime}"

# /tmp is often a fresh tmpfs; do not rely on directories baked into the image.
mkdir -p "$UV_CACHE_DIR" "$XDG_CACHE_HOME" "$XDG_RUNTIME_DIR" || true

# Never fail a chmod on a directory we do not own (root-owned ~/.hermes from
# a prior image layer, or a platform that remounts the path).
ensure_writable_dir() {
  local dir="$1"
  mkdir -p "$dir"
  if [[ ! -w "$dir" ]]; then
    echo "[entrypoint] $dir is not writable by $(id -un) (uid=$(id -u)). The image must chown this path to the runtime user." >&2
    ls -ld "$dir" >&2 || true
    exit 1
  fi
  if [[ -O "$dir" ]]; then
    chmod 700 "$dir" || echo "[entrypoint] warning: chmod 700 $dir failed; continuing because the directory is writable" >&2
  else
    echo "[entrypoint] warning: $dir is writable but not owned by $(id -un); skipping chmod" >&2
  fi
}
ensure_writable_dir "$HERMES_HOME"
ensure_writable_dir "$HERMES_HOME"

# Sanitize AZURE_LLM_KEY in this process (and thus the later hermes gateway).
# A dashboard paste of .apikey often includes a trailing newline; Hermes would
# send it as part of Authorization and the server would 401. Always strip.
if [[ -n "${AZURE_LLM_KEY+x}" ]]; then
  AZURE_LLM_KEY="$(python3 -c 'import os,sys; sys.stdout.write((os.environ.get("AZURE_LLM_KEY") or "").strip())')"
  if [[ -z "$AZURE_LLM_KEY" ]]; then
    unset AZURE_LLM_KEY
  else
    export AZURE_LLM_KEY
  fi
fi


if [[ -n "${HERMES_CONFIG_B64:-}" ]]; then
  python3 - "$HERMES_HOME/config.yaml" <<'PYCFG'
import base64, os, pathlib, sys
path = pathlib.Path(sys.argv[1])
raw = base64.b64decode(os.environ["HERMES_CONFIG_B64"])
path.write_bytes(raw)
try:
    os.chmod(path, 0o644)
except OSError as exc:
    print(f"[entrypoint] warning: could not chmod {path}: {exc}", flush=True)
print(f"[entrypoint] wrote {path} from HERMES_CONFIG_B64", flush=True)
PYCFG
else
  cp "$APP_DIR/config.yaml" "$HERMES_HOME/config.yaml"
  echo "[entrypoint] installed config.yaml template" >&2
fi

# If AZURE_LLM_KEY is set, inject the literal key into the runtime config only
# (never committed). key_env alone can fail if ${VAR} expansion or the scoped
# .env loader misses; _match_new_style_provider then sends a literal placeholder.
# Strip CR/LF/spaces so a dashboard paste of .apikey cannot 401 on a trailing newline.
python3 - "$HERMES_HOME/config.yaml" <<'PYINJECT'
import json, os, pathlib, sys
path = pathlib.Path(sys.argv[1])
key = (os.environ.get("AZURE_LLM_KEY") or "").strip()
if not key:
    print("[entrypoint] AZURE_LLM_KEY unset; runtime config left without api_key", flush=True)
    raise SystemExit(0)
text = path.read_text()
needle = "    key_env: AZURE_LLM_KEY\n"
quoted = json.dumps(key)
insert = f"{needle}    api_key: {quoted}\n"
count = text.count(needle)
if count == 0:
    print("[entrypoint] warning: no key_env: AZURE_LLM_KEY lines to inject api_key under", flush=True)
    raise SystemExit(0)
# Idempotent: skip a key_env that already has a following api_key line.
out = []
i = 0
injected = 0
lines = text.splitlines(keepends=True)
while i < len(lines):
    line = lines[i]
    out.append(line)
    if line == "    key_env: AZURE_LLM_KEY\n" or line == "    key_env: AZURE_LLM_KEY\r\n":
        nxt = lines[i + 1] if i + 1 < len(lines) else ""
        if not nxt.lstrip().startswith("api_key:"):
            out.append(f"    api_key: {quoted}\n")
            injected += 1
    i += 1
path.write_text("".join(out))
try:
    os.chmod(path, 0o600)
except OSError as exc:
    print(f"[entrypoint] warning: could not chmod {path}: {exc}", flush=True)
print(f"[entrypoint] injected api_key under {injected} key_env: AZURE_LLM_KEY site(s)", flush=True)
PYINJECT

# Holographic memory provider: baked into the image at /opt/hermes-plugins (see Dockerfile);
# Hermes discovers memory providers under $HERMES_HOME/plugins/<name>.
if [[ -d /opt/hermes-plugins/holographic && ! -f "$HERMES_HOME/plugins/holographic/__init__.py" ]]; then
  mkdir -p "$HERMES_HOME/plugins"
  cp -r /opt/hermes-plugins/holographic "$HERMES_HOME/plugins/holographic"
  echo "[entrypoint] installed holographic memory plugin into $HERMES_HOME/plugins" >&2
fi

if [[ -f "$APP_DIR/SOUL.md" && ! -f "$HERMES_HOME/SOUL.md" ]]; then
  cp "$APP_DIR/SOUL.md" "$HERMES_HOME/SOUL.md"
fi

if [[ -n "${HERMES_AUTH_JSON_B64:-}" ]]; then
  python3 - "$HERMES_HOME/auth.json" <<'PYAUTH'
import base64, json, os, pathlib, sys
path = pathlib.Path(sys.argv[1])
raw = base64.b64decode(os.environ["HERMES_AUTH_JSON_B64"])
json.loads(raw)  # fail closed if it is not JSON
path.write_bytes(raw)
try:
    os.chmod(path, 0o600)
except OSError as exc:
    print(f"[entrypoint] warning: could not chmod {path}: {exc}", flush=True)
print("[entrypoint] wrote auth.json from HERMES_AUTH_JSON_B64", flush=True)
PYAUTH
else
  echo "[entrypoint] HERMES_AUTH_JSON_B64 unset; Codex OAuth (/model codex) will be unavailable" >&2
fi

# Public webhook URL. Render injects RENDER_EXTERNAL_URL / RENDER_EXTERNAL_HOSTNAME.
if [[ -z "${TELEGRAM_WEBHOOK_URL:-}" ]]; then
  if [[ -n "${RENDER_EXTERNAL_URL:-}" ]]; then
    export TELEGRAM_WEBHOOK_URL="${RENDER_EXTERNAL_URL%/}/telegram"
  elif [[ -n "${RENDER_EXTERNAL_HOSTNAME:-}" ]]; then
    export TELEGRAM_WEBHOOK_URL="https://${RENDER_EXTERNAL_HOSTNAME}/telegram"
  elif [[ "${HERMES_SETUP_ONLY:-}" == "1" ]]; then
    export TELEGRAM_WEBHOOK_URL="https://example.invalid/telegram"
  else
    echo "[entrypoint] TELEGRAM_WEBHOOK_URL is required (or RENDER_EXTERNAL_URL on Render)" >&2
    exit 1
  fi
fi

export TELEGRAM_WEBHOOK_PORT="$HERMES_INTERNAL_PORT"
export TELEGRAM_WEBHOOK_HOST="${TELEGRAM_WEBHOOK_HOST:-127.0.0.1}"

if [[ -z "${TELEGRAM_WEBHOOK_SECRET:-}" ]]; then
  TELEGRAM_WEBHOOK_SECRET="$(openssl rand -hex 32)"
  export TELEGRAM_WEBHOOK_SECRET
  echo "[entrypoint] generated TELEGRAM_WEBHOOK_SECRET for this boot; set it in Render env to keep it stable across restarts" >&2
fi

# Persist allowlisted secrets into ~/.hermes/.env so Hermes' scoped loader sees them.
python3 - "$HERMES_HOME/.env" <<'PYENV'
import os, pathlib, sys
path = pathlib.Path(sys.argv[1])
keys = [
    "TELEGRAM_BOT_TOKEN",
    "TELEGRAM_ALLOWED_USERS",
    "TELEGRAM_WEBHOOK_URL",
    "TELEGRAM_WEBHOOK_SECRET",
    "TELEGRAM_WEBHOOK_PORT",
    "TELEGRAM_WEBHOOK_HOST",
    "OPENROUTER_API_KEY",
    "AZURE_LLM_KEY",
]
lines = []
written = []
for key in keys:
    val = os.environ.get(key)
    if val is None:
        continue
    val = val.strip()
    if val == "":
        continue
    lines.append(f"{key}={val}")
    written.append(key)
path.write_text("\n".join(lines) + "\n")
try:
    os.chmod(path, 0o600)
except OSError as exc:
    print(f"[entrypoint] warning: could not chmod {path}: {exc}", flush=True)
print("[entrypoint] wrote .env with: " + ", ".join(written), flush=True)
PYENV

# Restore memories/ and state.db before Hermes reads them. A missing snapshot
# (first boot) or a sync error must not block startup. MEMORY_SYNC_TOKEN is
# not written into .env; memory_sync.py reads it from the process environment.
python3 "$APP_DIR/memory_sync.py" pull || echo "[entrypoint] warning: memory sync pull failed; continuing" >&2

if [[ "${HERMES_SETUP_ONLY:-}" == "1" ]]; then
  echo "[entrypoint] HERMES_SETUP_ONLY=1; skipping process start" >&2
  exit 0
fi

if [[ -z "${TELEGRAM_BOT_TOKEN:-}" ]]; then
  echo "[entrypoint] TELEGRAM_BOT_TOKEN is required" >&2
  exit 1
fi

echo "[entrypoint] webhook url path=/telegram internal_port=${HERMES_INTERNAL_PORT} public_port=${PORT}" >&2

python3 "$APP_DIR/health_proxy.py" \
  --listen 0.0.0.0 \
  --port "$PORT" \
  --upstream "http://127.0.0.1:${HERMES_INTERNAL_PORT}" &
PROXY_PID=$!
SYNC_PID=""
MEMORY_FLUSHED=0
SHUTTING_DOWN=0

# kill -0 is true for zombies, so a dead child looks alive until it is reaped.
child_dead() {
  local pid="$1" state
  [[ -n "$pid" ]] || return 0
  if ! kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  state="$(awk '/^State:/ { print $2 }' "/proc/${pid}/status" 2>/dev/null || true)"
  [[ "$state" == "Z" ]]
}

# Stop the interval loop, then PUT one snapshot. Idempotent.
flush_memory() {
  if [[ "$MEMORY_FLUSHED" -eq 1 ]]; then
    return 0
  fi
  MEMORY_FLUSHED=1
  if [[ -n "${SYNC_PID:-}" ]]; then
    kill -TERM "$SYNC_PID" 2>/dev/null || true
    wait "$SYNC_PID" 2>/dev/null || true
    SYNC_PID=""
  fi
  if [[ -n "${MEMORY_SYNC_URL:-}" && -n "${MEMORY_SYNC_TOKEN:-}" ]]; then
    python3 "$APP_DIR/memory_sync.py" push || echo "[entrypoint] warning: memory sync push failed; continuing" >&2
  fi
}

# SIGTERM/INT: ask Hermes to exit so SQLite closes, then the wait loop flushes.
# Skip-gateway mode blocks in `wait` on the proxy, so stop that process here.
shutdown() {
  SHUTTING_DOWN=1
  echo "[entrypoint] shutting down" >&2
  if [[ -n "${HERMES_PID:-}" ]]; then
    kill -TERM "$HERMES_PID" 2>/dev/null || true
  fi
  if [[ -n "${SYNC_PID:-}" ]]; then
    kill -TERM "$SYNC_PID" 2>/dev/null || true
  fi
  if [[ "${HERMES_SKIP_GATEWAY:-}" == "1" ]]; then
    kill "$PROXY_PID" 2>/dev/null || true
  fi
}
trap shutdown TERM INT

if [[ "${HERMES_SKIP_GATEWAY:-}" == "1" ]]; then
  echo "[entrypoint] HERMES_SKIP_GATEWAY=1; health proxy only" >&2
  wait "$PROXY_PID"
  exit $?
fi

# Interval push while Hermes is up. The loop exits on SIGTERM without pushing;
# flush_memory sends the final snapshot after Hermes has stopped.
# .memory-sync-ready exists only after this boot's pull confirmed an empty
# snapshot or applied one. Without it, uploads would replace remote history
# with whatever a fresh disk created during an outage.
if [[ -n "${MEMORY_SYNC_URL:-}" && -n "${MEMORY_SYNC_TOKEN:-}" ]]; then
  if [[ -f "$HERMES_HOME/.memory-sync-ready" && ! -L "$HERMES_HOME/.memory-sync-ready" ]] \
      && [[ "$(cat "$HERMES_HOME/.memory-sync-ready" 2>/dev/null || true)" == "ok" ]]; then
    python3 "$APP_DIR/memory_sync.py" loop &
    SYNC_PID=$!
  else
    echo "[entrypoint] memory sync uploads held (snapshot restore did not succeed)" >&2
  fi
fi

# --external-supervisor: in-chat restart/update should exit so Render restarts the container.
# --accept-hooks: no TTY on Render.
set +e
hermes gateway run --external-supervisor --accept-hooks &
HERMES_PID=$!
set -e

finish() {
  local code="$1" _i
  if [[ -n "${HERMES_PID:-}" ]]; then
    if ! child_dead "$HERMES_PID"; then
      kill -TERM "$HERMES_PID" 2>/dev/null || true
      for _i in 1 2 3 4 5 6 7 8 9 10; do
        child_dead "$HERMES_PID" && break
        sleep 0.5
      done
      if ! child_dead "$HERMES_PID"; then
        kill -KILL "$HERMES_PID" 2>/dev/null || true
      fi
    fi
    wait "$HERMES_PID" 2>/dev/null || true
    HERMES_PID=""
  fi
  flush_memory
  if [[ -n "${PROXY_PID:-}" ]]; then
    kill "$PROXY_PID" 2>/dev/null || true
    wait "$PROXY_PID" 2>/dev/null || true
    PROXY_PID=""
  fi
  exit "$code"
}

# Exit if either process dies so Render can restart the service.
while true; do
  if [[ "$SHUTTING_DOWN" -eq 1 ]]; then
    finish 0
  fi
  if [[ -n "${SYNC_PID:-}" ]] && child_dead "$SYNC_PID"; then
    echo "[entrypoint] memory sync loop exited; continuing without interval push" >&2
    wait "$SYNC_PID" 2>/dev/null || true
    SYNC_PID=""
  fi
  if child_dead "$PROXY_PID"; then
    echo "[entrypoint] health proxy exited" >&2
    code=0
    wait "$PROXY_PID" || code=$?
    PROXY_PID=""
    finish "$code"
  fi
  if child_dead "$HERMES_PID"; then
    echo "[entrypoint] hermes gateway exited" >&2
    code=0
    wait "$HERMES_PID" || code=$?
    HERMES_PID=""
    finish "$code"
  fi
  sleep 1
done
