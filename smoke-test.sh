#!/usr/bin/env bash
# Isolated smoke test. Does not use the real Telegram token, does not call
# setWebhook, and does not touch the live ~/.hermes gateway.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
STAMP="$$"
WORK="${TMPDIR:-/tmp}/hermes-render-smoke-${STAMP}"
cleanup() { chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK" 2>/dev/null || true; }
trap cleanup EXIT
mkdir -p "$WORK/home" "$WORK/proxy" "$WORK/upstream"
chmod 700 "$WORK"

export HOME="$WORK/home"
export HERMES_HOME="$WORK/home/.hermes"
unset TELEGRAM_BOT_TOKEN TELEGRAM_ALLOWED_USERS TELEGRAM_WEBHOOK_URL TELEGRAM_WEBHOOK_SECRET
unset TELEGRAM_WEBHOOK_PORT TELEGRAM_WEBHOOK_HOST HERMES_AUTH_JSON_B64 HERMES_CONFIG_B64
# Keep the real OPENROUTER / Azure keys out of the test .env
unset OPENROUTER_API_KEY AZURE_LLM_KEY

echo "== 1. entrypoint setup-only (dummy secrets, isolated HERMES_HOME) =="
export TELEGRAM_BOT_TOKEN="dummy-token-do-not-use"
export TELEGRAM_ALLOWED_USERS="111111111"
export TELEGRAM_WEBHOOK_URL="https://example.invalid/telegram"
export TELEGRAM_WEBHOOK_SECRET="$(openssl rand -hex 32)"
export OPENROUTER_API_KEY="dummy-openrouter-key-not-real"
export HERMES_AUTH_JSON_B64="$(printf '%s' '{"version":1,"providers":{},"active_provider":"openai-codex"}' | base64 -w0)"
export HERMES_SETUP_ONLY=1
# Also cover RENDER_EXTERNAL_URL derivation in a subshell with URL unset
bash -n "$ROOT/entrypoint.sh"

"$ROOT/entrypoint.sh"
test -f "$HERMES_HOME/config.yaml"
test -f "$HERMES_HOME/.env"
test -f "$HERMES_HOME/auth.json"
test -f "$HERMES_HOME/SOUL.md"
# .env must contain names but we only print names
python3 - "$HERMES_HOME" <<'PY'
import json, os, stat, sys
from pathlib import Path
home = Path(sys.argv[1])
env_mode = stat.S_IMODE(home.joinpath(".env").stat().st_mode)
auth_mode = stat.S_IMODE(home.joinpath("auth.json").stat().st_mode)
assert env_mode == 0o600, hex(env_mode)
assert auth_mode == 0o600, hex(auth_mode)
keys = [line.split("=",1)[0] for line in home.joinpath(".env").read_text().splitlines() if line and not line.startswith("#")]
expected = [
    "TELEGRAM_BOT_TOKEN",
    "TELEGRAM_ALLOWED_USERS",
    "TELEGRAM_WEBHOOK_URL",
    "TELEGRAM_WEBHOOK_SECRET",
    "TELEGRAM_WEBHOOK_PORT",
    "TELEGRAM_WEBHOOK_HOST",
    "OPENROUTER_API_KEY",
]
assert keys == expected, keys
auth = json.loads(home.joinpath("auth.json").read_text())
assert auth["active_provider"] == "openai-codex"
print("setup-only OK; .env keys:", ", ".join(keys), "; modes 600")
assert "AZURE_LLM_KEY" not in keys, keys
cfg = home.joinpath("config.yaml").read_text()
assert "key_env: AZURE_LLM_KEY" in cfg
assert "${AZURE_LLM_KEY}" not in cfg
assert "api_key:" not in cfg
print("setup-only config has key_env only (no api_key, no ${} placeholder)")
PY

echo "== 1b. entrypoint writes AZURE_LLM_KEY only when set =="
WITHKEY="$WORK/withkey"
mkdir -p "$WITHKEY/home"
(
  export HOME="$WITHKEY/home"
  export HERMES_HOME="$WITHKEY/home/.hermes"
  export HERMES_SETUP_ONLY=1
  export AZURE_LLM_KEY="dummy-azure-llm-key-not-real"
  "$ROOT/entrypoint.sh" >/dev/null
)
python3 - "$WITHKEY/home/.hermes" <<'PYKEY'
from pathlib import Path
import stat, sys
home = Path(sys.argv[1])
keys = [line.split("=",1)[0] for line in home.joinpath(".env").read_text().splitlines() if line and not line.startswith("#")]
assert "AZURE_LLM_KEY" in keys, keys
vals = dict(line.split("=",1) for line in home.joinpath(".env").read_text().splitlines() if "=" in line)
assert vals["AZURE_LLM_KEY"] == "dummy-azure-llm-key-not-real"
cfg = home.joinpath("config.yaml").read_text()
assert "key_env: AZURE_LLM_KEY" in cfg
assert cfg.count('api_key: "dummy-azure-llm-key-not-real"') == 3, "expected api_key under provider + 2 aliases"
assert "${AZURE_LLM_KEY}" not in cfg
mode = stat.S_IMODE(home.joinpath("config.yaml").stat().st_mode)
assert mode == 0o600, hex(mode)
print("AZURE_LLM_KEY written when set; runtime api_key injected at 3 sites; config mode 600")
PYKEY

echo "== 1c. trailing newline/CR on AZURE_LLM_KEY is stripped =="
STRIP="$WORK/stripkey"
mkdir -p "$STRIP/home"
(
  export HOME="$STRIP/home"
  export HERMES_HOME="$STRIP/home/.hermes"
  export HERMES_SETUP_ONLY=1
  # Simulate a dashboard paste of .apikey (file has a trailing newline).
  export AZURE_LLM_KEY=$'dummy-azure-llm-key-not-real\r\n'
  "$ROOT/entrypoint.sh" >/dev/null
)
python3 - "$STRIP/home/.hermes" <<'PYSTRIP'
from pathlib import Path
import sys
home = Path(sys.argv[1])
vals = dict(line.split("=",1) for line in home.joinpath(".env").read_text().splitlines() if "=" in line)
assert vals["AZURE_LLM_KEY"] == "dummy-azure-llm-key-not-real", "env value was not stripped"
cfg = home.joinpath("config.yaml").read_text()
assert 'api_key: "dummy-azure-llm-key-not-real"' in cfg
assert "\r" not in cfg
print("trailing CR/LF stripped from AZURE_LLM_KEY before .env and runtime config")
PYSTRIP
unset AZURE_LLM_KEY


echo "== 2. RENDER_EXTERNAL_URL derivation =="
DERIVE="$WORK/derive"
mkdir -p "$DERIVE/home"
(
  export HOME="$DERIVE/home"
  export HERMES_HOME="$DERIVE/home/.hermes"
  unset TELEGRAM_WEBHOOK_URL
  export RENDER_EXTERNAL_URL="https://ablation-bot-test.onrender.com"
  export HERMES_SETUP_ONLY=1
  export TELEGRAM_BOT_TOKEN="dummy-token-do-not-use"
  export TELEGRAM_ALLOWED_USERS="111111111"
  export TELEGRAM_WEBHOOK_SECRET="$(openssl rand -hex 32)"
  "$ROOT/entrypoint.sh" >/tmp/hermes-render-derive.log 2>&1
)
python3 - "$DERIVE/home/.hermes/.env" <<'PY'
from pathlib import Path
import sys
vals = dict(line.split("=",1) for line in Path(sys.argv[1]).read_text().splitlines() if "=" in line)
url = vals.get("TELEGRAM_WEBHOOK_URL", "")
assert url == "https://ablation-bot-test.onrender.com/telegram", url
print("derived TELEGRAM_WEBHOOK_URL path is /telegram")
PY

echo "== 3. hermes config parse (local v0.23.4 binary, isolated HERMES_HOME) =="
# Reuse the setup-only home from step 1. Do not start the gateway.
/home/box/.local/bin/hermes config get model.default
/home/box/.local/bin/hermes config get model.provider
/home/box/.local/bin/hermes config get model.base_url
/home/box/.local/bin/hermes config get model_aliases.codex.model
/home/box/.local/bin/hermes config get model_aliases.codex.provider
/home/box/.local/bin/hermes config get model_aliases.lightning.model
/home/box/.local/bin/hermes config get model_aliases.uncensored.provider
/home/box/.local/bin/hermes config get model_aliases.heretic.provider
/home/box/.local/bin/hermes config get model_aliases.nemotron.provider

python3 - "$HERMES_HOME/config.yaml" <<'PY'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
assert "_config_version: 54" in text
assert "nvidia/nemotron-3-ultra-550b-a55b:free" in text
assert re.search(r"^  provider: openrouter$", text, re.M)
assert "ollama-local" not in text
assert "11434" not in text
assert "nvidia/nemotron-3.5-lightning:free" in text
assert "gpt-6-luna" in text
assert "openai-codex" in text
assert "providers:" in text
assert "azure-llm:" in text
assert "azure-llm-fast:" in text
assert "aurum-4b" in text
assert "qwen3-8b-heretic" in text
assert "key_env: AZURE_LLM_KEY" in text
assert "${AZURE_LLM_KEY}" not in text
assert "api_key:" not in text  # this HERMES_HOME had no AZURE_LLM_KEY
assert "ablation-llm-jf.belgiumcentral.cloudapp.azure.com" in text
assert re.search(r"^stt:\n  enabled: false$", text, re.M)
print("config assertions OK (no ollama, aliases present, key_env only, no placeholder)")
PY

echo "== 4. health proxy: GET /health 200 and /telegram forwards =="
UP_PORT=18081
LISTEN_PORT=18000
python3 - "$UP_PORT" <<'PYUP' &
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class H(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        secret = self.headers.get("X-Telegram-Bot-Api-Secret-Token", "")
        payload = {"ok": True, "path": self.path, "secret_echo": "yes" if secret else "no", "bytes": len(body)}
        data = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        data = b'{"ok":true}\n'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PYUP
UP_PID=$!

python3 "$ROOT/health_proxy.py" --listen 127.0.0.1 --port "$LISTEN_PORT" --upstream "http://127.0.0.1:${UP_PORT}" &
PROXY_PID=$!
trap 'kill $UP_PID $PROXY_PID 2>/dev/null || true; cleanup' EXIT

for i in $(seq 1 25); do
  curl -sf "http://127.0.0.1:${LISTEN_PORT}/health" >/dev/null && break
  sleep 0.1
  if [[ "$i" -eq 25 ]]; then
    echo "health proxy did not start" >&2
    exit 1
  fi
done

HEALTH="$(curl -sS -o /tmp/hermes-health-body -w '%{http_code}' "http://127.0.0.1:${LISTEN_PORT}/health")"
test "$HEALTH" = "200"
python3 - <<'PY'
import json
from pathlib import Path
body = json.loads(Path("/tmp/hermes-health-body").read_text())
assert body["status"] == "ok"
print("GET /health -> 200", body)
PY

ROOT_CODE="$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:${LISTEN_PORT}/")"
test "$ROOT_CODE" = "200"
echo "GET / -> $ROOT_CODE"

TG="$(curl -sS -o /tmp/hermes-tg-body -w '%{http_code}' \
  -H "X-Telegram-Bot-Api-Secret-Token: test-secret" \
  -H "Content-Type: application/json" \
  -d '{"update_id":1}' \
  "http://127.0.0.1:${LISTEN_PORT}/telegram")"
test "$TG" = "200"
python3 - <<'PY'
import json
from pathlib import Path
body = json.loads(Path("/tmp/hermes-tg-body").read_text())
assert body["ok"] is True
assert body["path"] == "/telegram"
assert body["secret_echo"] == "yes"
print("POST /telegram forwarded with secret header")
PY

# 502 when upstream is down should not break /health
kill "$UP_PID" 2>/dev/null || true
wait "$UP_PID" 2>/dev/null || true
DOWN="$(curl -sS -o /dev/null -w '%{http_code}' -d '{}' "http://127.0.0.1:${LISTEN_PORT}/telegram" || true)"
test "$DOWN" = "502"
HEALTH2="$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:${LISTEN_PORT}/health")"
test "$HEALTH2" = "200"
echo "upstream down: /telegram $DOWN, /health still $HEALTH2"

kill "$PROXY_PID" 2>/dev/null || true
wait "$PROXY_PID" 2>/dev/null || true
trap cleanup EXIT

echo "== 5. print-env-values.sh --names-only =="
# Run names-only against the isolated dummy home (no real secrets).
"$ROOT/print-env-values.sh" --names-only

echo "== 6. confirm live local gateway was not disturbed =="
pgrep -f "hermes.*gateway run" >/dev/null
echo "live hermes gateway still running"

echo
echo "SMOKE TEST PASSED"
echo "Docker was not available; image was not built."
echo "Did not start hermes gateway in webhook mode (would call Telegram setWebhook)."
