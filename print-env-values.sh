#!/usr/bin/env bash
# Emit Render env values for pasting into the dashboard.
#
# Usage:
#   /workspace/hermes-render/print-env-values.sh --out /tmp/render-env-values.txt
#   /workspace/hermes-render/print-env-values.sh --names-only
#
# Do not run this so that secret values print to a logged transcript.
# Writes KEY=value lines. chmod 600 on --out files.
set -euo pipefail

HERMES_HOME="${HERMES_HOME:-${HOME}/.hermes}"
ENV_FILE="${HERMES_HOME}/.env"
AUTH_FILE="${HERMES_HOME}/auth.json"
SECRET_FILE="${HERMES_HOME}/render-webhook-secret"
WEBHOOK_PLACEHOLDER="https://<YOUR-SERVICE>.onrender.com/telegram"

NAMES_ONLY=0
OUT=""
OMIT=()

usage() {
  echo "Usage: $0 [--names-only] [--out FILE] [--omit KEY]..." >&2
  exit 2
}

should_omit() {
  local key="$1" item
  for item in "${OMIT[@]+"${OMIT[@]}"}"; do
    if [[ "$item" == "$key" ]]; then
      return 0
    fi
  done
  return 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --names-only) NAMES_ONLY=1; shift ;;
    --out)
      OUT="${2:-}"
      [[ -n "$OUT" ]] || usage
      shift 2
      ;;
    --omit)
      [[ -n "${2:-}" ]] || usage
      OMIT+=("$2")
      shift 2
      ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

# Load ~/.hermes/.env into this process without exporting to child logs.
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

if [[ -z "${TELEGRAM_WEBHOOK_SECRET:-}" ]]; then
  if [[ -f "$SECRET_FILE" ]]; then
    TELEGRAM_WEBHOOK_SECRET="$(tr -d '[:space:]' < "$SECRET_FILE")"
  else
    TELEGRAM_WEBHOOK_SECRET="$(openssl rand -hex 32)"
    if [[ "$NAMES_ONLY" -eq 0 ]]; then
      umask 077
      printf '%s\n' "$TELEGRAM_WEBHOOK_SECRET" > "$SECRET_FILE"
      chmod 600 "$SECRET_FILE"
    fi
  fi
fi

if [[ -z "${TELEGRAM_WEBHOOK_URL:-}" ]]; then
  TELEGRAM_WEBHOOK_URL="$WEBHOOK_PLACEHOLDER"
fi

if [[ -z "${HERMES_AUTH_JSON_B64:-}" && -f "$AUTH_FILE" ]]; then
  if base64 -w0 /dev/null >/dev/null 2>&1; then
    HERMES_AUTH_JSON_B64="$(base64 -w0 "$AUTH_FILE")"
  else
    HERMES_AUTH_JSON_B64="$(base64 "$AUTH_FILE" | tr -d '\n')"
  fi
fi

emit() {
  local name="$1" value="${2-}"
  if [[ "$NAMES_ONLY" -eq 1 ]]; then
    printf '%s\n' "$name"
    return
  fi
  if [[ -z "$value" ]]; then
    printf '%s=\n' "$name"
    return
  fi
  printf '%s=%s\n' "$name" "$value"
}

emit_all() {
  should_omit TELEGRAM_BOT_TOKEN || emit TELEGRAM_BOT_TOKEN "${TELEGRAM_BOT_TOKEN:-}"
  should_omit TELEGRAM_ALLOWED_USERS || emit TELEGRAM_ALLOWED_USERS "${TELEGRAM_ALLOWED_USERS:-}"
  should_omit TELEGRAM_WEBHOOK_SECRET || emit TELEGRAM_WEBHOOK_SECRET "${TELEGRAM_WEBHOOK_SECRET:-}"
  should_omit TELEGRAM_WEBHOOK_URL || emit TELEGRAM_WEBHOOK_URL "${TELEGRAM_WEBHOOK_URL:-}"
  should_omit OPENROUTER_API_KEY || emit OPENROUTER_API_KEY "${OPENROUTER_API_KEY:-}"
  should_omit AZURE_LLM_KEY || emit AZURE_LLM_KEY "${AZURE_LLM_KEY:-}"
  should_omit MEMORY_SYNC_URL || emit MEMORY_SYNC_URL "${MEMORY_SYNC_URL:-}"
  should_omit MEMORY_SYNC_TOKEN || emit MEMORY_SYNC_TOKEN "${MEMORY_SYNC_TOKEN:-}"
  should_omit HERMES_AUTH_JSON_B64 || emit HERMES_AUTH_JSON_B64 "${HERMES_AUTH_JSON_B64:-}"
}

if [[ -n "$OUT" ]]; then
  emit_all > "$OUT"
else
  emit_all
fi

if [[ -n "$OUT" ]]; then
  chmod 600 "$OUT"
  echo "Wrote names and values to $OUT (mode 600)." >&2
  if [[ "$NAMES_ONLY" -eq 0 ]]; then
    # Confirm presence only — never print values.
    PRINT_ENV_OMIT="$(IFS=,; echo "${OMIT[*]-}")"
    export PRINT_ENV_OMIT
    python3 - "$OUT" <<'PYCHK'
import os, sys
from pathlib import Path
path = Path(sys.argv[1])
omit = {k for k in os.environ.get("PRINT_ENV_OMIT", "").split(",") if k}
required = [
    "TELEGRAM_BOT_TOKEN",
    "TELEGRAM_ALLOWED_USERS",
    "TELEGRAM_WEBHOOK_SECRET",
    "TELEGRAM_WEBHOOK_URL",
    "OPENROUTER_API_KEY",
    "HERMES_AUTH_JSON_B64",
]
required = [k for k in required if k not in omit]
present = {}
for line in path.read_text().splitlines():
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, _, v = line.partition("=")
    present[k] = bool(v)
missing = [k for k in required if k not in present]
empty = [k for k in required if present.get(k) is False]
print("keys present:", ", ".join(present.keys()))
if missing:
    print("MISSING keys:", ", ".join(missing), file=sys.stderr)
if empty:
    print("EMPTY values (fill before pasting into Render):", ", ".join(empty), file=sys.stderr)
    sys.exit(1)
print("all required keys have non-empty values")
PYCHK
  fi
fi
