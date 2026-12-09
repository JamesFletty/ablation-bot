#!/usr/bin/env bash
# Isolated smoke test. Does not use the real Telegram token, does not call
# setWebhook, and does not touch the live ~/.hermes gateway.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
STAMP="$$"
WORK="${TMPDIR:-/tmp}/hermes-render-smoke-${STAMP}"
cleanup() {
  if [[ -n "${SYNC_SRV_PID:-}" ]]; then kill "$SYNC_SRV_PID" 2>/dev/null || true; fi
  if [[ -n "${DB_HOLDER_PID:-}" ]]; then kill "$DB_HOLDER_PID" 2>/dev/null || true; fi
  if [[ -n "${EP_PID:-}" ]]; then kill -9 "$EP_PID" 2>/dev/null || true; fi
  if [[ -n "${SHUT_SRV_PID:-}" ]]; then kill "$SHUT_SRV_PID" 2>/dev/null || true; fi
  chmod -R u+w "$WORK" 2>/dev/null || true
  rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT
mkdir -p "$WORK/home" "$WORK/proxy" "$WORK/upstream"
chmod 700 "$WORK"

export HOME="$WORK/home"
export HERMES_HOME="$WORK/home/.hermes"
GATEWAY_AT_START=0
if pgrep -f "hermes.*gateway run" >/dev/null 2>&1; then
  GATEWAY_AT_START=1
fi
unset TELEGRAM_BOT_TOKEN TELEGRAM_ALLOWED_USERS TELEGRAM_WEBHOOK_URL TELEGRAM_WEBHOOK_SECRET
unset TELEGRAM_WEBHOOK_PORT TELEGRAM_WEBHOOK_HOST HERMES_AUTH_JSON_B64 HERMES_CONFIG_B64
# Keep the real OPENROUTER / Azure keys out of the test .env
unset OPENROUTER_API_KEY AZURE_LLM_KEY
unset MEMORY_SYNC_URL MEMORY_SYNC_TOKEN MEMORY_SYNC_INTERVAL_SECONDS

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
injected = cfg.count('api_key: "dummy-azure-llm-key-not-real"')
# azure-llm and aliases uncensored, heretic.
assert injected == 3, injected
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

echo "== 2b. memory sync pull/push (local snapshot server, no live gateway) =="
SYNC_PORT_FILE="$WORK/sync.port"
python3 - "$SYNC_PORT_FILE" <<'PYSRV' &
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

port_file = Path(sys.argv[1])
store = {"body": None}

class H(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def _path_ok(self):
        return self.path.split("?", 1)[0].rstrip("/") == "/hermes-sync/snapshot"
    def _auth_ok(self):
        return self.headers.get("Authorization") == "Bearer sync-token-should-not-log"
    def do_GET(self):
        if not self._path_ok():
            self.send_error(404)
            return
        if not self._auth_ok():
            self.send_error(401)
            return
        body = store["body"]
        if body is None:
            self.send_error(404)
            return
        data = body
        self.send_response(200)
        self.send_header("Content-Type", "application/gzip")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_PUT(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        if not self._path_ok() or not self._auth_ok():
            self.send_error(401 if self._path_ok() else 404)
            return
        store["body"] = body
        self.send_response(204)
        self.end_headers()

httpd = ThreadingHTTPServer(("127.0.0.1", 0), H)
port_file.write_text(str(httpd.server_address[1]))
httpd.serve_forever()
PYSRV
SYNC_SRV_PID=$!
for i in $(seq 1 50); do
  [[ -s "$SYNC_PORT_FILE" ]] && break
  sleep 0.05
done
SYNC_PORT="$(cat "$SYNC_PORT_FILE")"
test -n "$SYNC_PORT"

SRC="$WORK/sync-src"
mkdir -p "$SRC/memories/notes"
printf 'remember the azure box\n' > "$SRC/memories/MEMORY.md"
printf 'user likes short answers\n' > "$SRC/memories/USER.md"
printf 'nested note\n' > "$SRC/memories/notes/nested.md"
printf 'SECRET_ENV_MARKER\n' > "$SRC/.env"
printf 'SECRET_CONFIG_MARKER\n' > "$SRC/config.yaml"
# Hold a WAL connection open so push has to snapshot a live database.
python3 - "$SRC/state.db" <<'PYDB' &
import sqlite3, sys, time
conn = sqlite3.connect(sys.argv[1])
conn.execute("PRAGMA journal_mode=WAL")
conn.execute("create table if not exists notes (body text)")
conn.execute("delete from notes")
conn.execute("insert into notes values ('session-row')")
conn.commit()
time.sleep(60)
PYDB
DB_HOLDER_PID=$!
for _i in $(seq 1 50); do
  if python3 - "$SRC/state.db" <<'PY' >/dev/null 2>&1
import sqlite3, sys
row = sqlite3.connect(sys.argv[1]).execute("select body from notes").fetchone()
raise SystemExit(0 if row == ("session-row",) else 1)
PY
  then
    break
  fi
  sleep 0.05
done

python3 - "$ROOT" "$SRC" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import memory_sync
memory_sync.mark_restore_ok(Path(sys.argv[2]))
PY
(
  export HERMES_HOME="$SRC"
  export MEMORY_SYNC_URL="http://127.0.0.1:${SYNC_PORT}/hermes-sync"
  export MEMORY_SYNC_TOKEN="sync-token-should-not-log"
  python3 "$ROOT/memory_sync.py" push >"$WORK/push.out" 2>"$WORK/push.err"
)
if grep -F "sync-token-should-not-log" "$WORK/push.out" "$WORK/push.err"; then
  echo "memory sync logged the bearer token" >&2
  exit 1
fi
python3 - "$ROOT" "$WORK" "$SRC" <<'PY'
import io, sys, tarfile
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from memory_sync import snapshot_url
assert snapshot_url("https://h.example/hermes-sync") == "https://h.example/hermes-sync/snapshot"
assert snapshot_url("https://h.example/hermes-sync/") == "https://h.example/hermes-sync/snapshot"
assert snapshot_url("https://h.example/hermes-sync/snapshot") == "https://h.example/hermes-sync/snapshot"
assert snapshot_url("https://h.example/hermes-sync/snapshot/") == "https://h.example/hermes-sync/snapshot"
work = Path(sys.argv[2])
# Re-push is already done; read the server by pulling into an empty home via the module.
print("snapshot url convention OK")
PY

REST="$WORK/sync-rest"
mkdir -p "$REST/memories"
printf 'stale local memory\n' > "$REST/memories/old.md"
printf 'do not wipe\n' > "$REST/config.yaml"
(
  export HERMES_HOME="$REST"
  export MEMORY_SYNC_URL="http://127.0.0.1:${SYNC_PORT}/hermes-sync/"
  export MEMORY_SYNC_TOKEN="sync-token-should-not-log"
  python3 "$ROOT/memory_sync.py" pull >"$WORK/pull.out" 2>"$WORK/pull.err"
)
if grep -F "sync-token-should-not-log" "$WORK/pull.out" "$WORK/pull.err"; then
  echo "memory sync pull logged the bearer token" >&2
  exit 1
fi
python3 - "$REST" "$SRC" <<'PY'
import sqlite3, sys
from pathlib import Path
rest = Path(sys.argv[1])
assert rest.joinpath("memories/MEMORY.md").read_text() == "remember the azure box\n"
assert rest.joinpath("memories/USER.md").read_text() == "user likes short answers\n"
assert rest.joinpath("memories/notes/nested.md").read_text() == "nested note\n"
assert not rest.joinpath("memories/old.md").exists(), "snapshot must replace memories/"
assert rest.joinpath("config.yaml").read_text() == "do not wipe\n"
assert not rest.joinpath(".env").exists()
row = sqlite3.connect(rest / "state.db").execute("select body from notes").fetchone()
assert row == ("session-row",), row
print("pull restored memories and state.db; left config.yaml alone")
PY

# Non-sqlite db falls back to copying wal/shm. Secrets outside memories stay out.
RAW="$WORK/sync-raw"
mkdir -p "$RAW/memories"
printf 'raw-memory\n' > "$RAW/memories/MEMORY.md"
printf 'not-a-database' > "$RAW/state.db"
printf 'wal-bytes' > "$RAW/state.db-wal"
printf 'shm-bytes' > "$RAW/state.db-shm"
printf 'SECRET_ENV_MARKER\n' > "$RAW/.env"
python3 - "$ROOT" "$RAW" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import memory_sync
memory_sync.mark_restore_ok(Path(sys.argv[2]))
PY
(
  export HERMES_HOME="$RAW"
  export MEMORY_SYNC_URL="http://127.0.0.1:${SYNC_PORT}/hermes-sync/snapshot"
  export MEMORY_SYNC_TOKEN="sync-token-should-not-log"
  python3 "$ROOT/memory_sync.py" push >"$WORK/raw-push.out" 2>"$WORK/raw-push.err"
)
python3 - "$ROOT" "$WORK" <<'PY'
import gzip, io, sys, tarfile, urllib.request
sys.path.insert(0, sys.argv[1])
# The server is only reachable by the client; re-read via a fresh GET using the module's last push.
# Pull the body by asking the local server the same way memory_sync does.
from pathlib import Path
port = Path(sys.argv[2], "sync.port").read_text().strip()
req = urllib.request.Request(
    f"http://127.0.0.1:{port}/hermes-sync/snapshot",
    headers={"Authorization": "Bearer sync-token-should-not-log"},
)
with urllib.request.urlopen(req, timeout=5) as resp:
    data = resp.read()
assert data[:2] == b"\x1f\x8b"
with tarfile.open(fileobj=io.BytesIO(gzip.decompress(data)), mode="r:") as tar:
    names = sorted(m.name for m in tar.getmembers())
assert "memories/MEMORY.md" in names
assert "state.db" in names
assert "state.db-wal" in names
assert "state.db-shm" in names
assert ".env" not in names
assert "config.yaml" not in names
assert ".memory-sync-ready" not in names
print("fallback archive has db+wal+shm and no secrets:", ", ".join(names))
PY

# Unsafe member must not apply, and must not clobber an existing memory file.
python3 - "$ROOT" "$REST" <<'PY'
import io, sys, tarfile
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from memory_sync import apply_archive
rest = Path(sys.argv[2])
before = rest.joinpath("memories/MEMORY.md").read_text()
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:gz") as tar:
    payload = b"pwned\n"
    info = tarfile.TarInfo("../evil.txt")
    info.size = len(payload)
    tar.addfile(info, io.BytesIO(payload))
try:
    apply_archive(rest, buf.getvalue())
except ValueError as exc:
    assert "unsafe" in str(exc), exc
else:
    raise SystemExit("unsafe snapshot was accepted")
assert rest.joinpath("memories/MEMORY.md").read_text() == before
assert not (rest.parent / "evil.txt").exists()
print("unsafe snapshot rejected")
PY

kill "$DB_HOLDER_PID" 2>/dev/null || true
wait "$DB_HOLDER_PID" 2>/dev/null || true

# Entrypoint setup-only restores the raw snapshot and does not copy the token into .env.
EP="$WORK/sync-entry"
mkdir -p "$EP/home"
(
  export HOME="$EP/home"
  export HERMES_HOME="$EP/home/.hermes"
  export HERMES_SETUP_ONLY=1
  export TELEGRAM_BOT_TOKEN="dummy-token-do-not-use"
  export TELEGRAM_ALLOWED_USERS="111111111"
  export TELEGRAM_WEBHOOK_URL="https://example.invalid/telegram"
  export TELEGRAM_WEBHOOK_SECRET="$(openssl rand -hex 32)"
  export MEMORY_SYNC_URL="http://127.0.0.1:${SYNC_PORT}/hermes-sync"
  export MEMORY_SYNC_TOKEN="sync-token-should-not-log"
  "$ROOT/entrypoint.sh" >"$WORK/entry-sync.out" 2>"$WORK/entry-sync.err"
)
if grep -F "sync-token-should-not-log" "$WORK/entry-sync.out" "$WORK/entry-sync.err"; then
  echo "entrypoint logged the memory sync token" >&2
  exit 1
fi
python3 - "$EP/home/.hermes" <<'PY'
from pathlib import Path
import sys
home = Path(sys.argv[1])
assert home.joinpath("memories/MEMORY.md").read_text() == "raw-memory\n"
text = home.joinpath(".env").read_text()
assert "MEMORY_SYNC_TOKEN" not in text
assert "MEMORY_SYNC_URL" not in text
assert home.joinpath(".memory-sync-ready").read_text() == "ok\n"
cfg = home.joinpath("config.yaml").read_text()
assert "qwen3-8b-heretic" in cfg
assert "raw-memory" not in cfg
print("entrypoint pull restored memory and left config/.env secrets layout intact")
PY

# First boot: 404 does not fail setup-only. Point at a path the server 404s by using a fresh server state.
# Clear is not available; use a closed port instead so the client logs a connection error and exits 0.
(
  export HOME="$WORK/home"
  export HERMES_HOME="$WORK/empty-boot/.hermes"
  mkdir -p "$HERMES_HOME"
  export HERMES_SETUP_ONLY=1
  export TELEGRAM_BOT_TOKEN="dummy-token-do-not-use"
  export TELEGRAM_ALLOWED_USERS="111111111"
  export TELEGRAM_WEBHOOK_URL="https://example.invalid/telegram"
  export TELEGRAM_WEBHOOK_SECRET="abc"
  export MEMORY_SYNC_URL="http://127.0.0.1:1/hermes-sync"
  export MEMORY_SYNC_TOKEN="sync-token-should-not-log"
  "$ROOT/entrypoint.sh" >"$WORK/empty-boot.out" 2>"$WORK/empty-boot.err"
)
grep -q "pull failed" "$WORK/empty-boot.out"
test ! -e "$WORK/empty-boot/.hermes/.memory-sync-ready"
echo "entrypoint continues when the snapshot endpoint is down"

# A failed or unusable restore must not upload over the remote snapshot.
python3 - "$SYNC_PORT" <<'PY'
import io, tarfile, urllib.request, sys
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:gz") as tar:
    payload = b"pwned\n"
    info = tarfile.TarInfo("../evil.txt")
    info.size = len(payload)
    tar.addfile(info, io.BytesIO(payload))
req = urllib.request.Request(
    f"http://127.0.0.1:{sys.argv[1]}/hermes-sync/snapshot",
    data=buf.getvalue(),
    method="PUT",
    headers={
        "Authorization": "Bearer sync-token-should-not-log",
        "Content-Type": "application/gzip",
    },
)
with urllib.request.urlopen(req, timeout=5) as resp:
    assert resp.status in (200, 204)
print("planted unsafe snapshot on the server")
PY
HELD="$WORK/held"
mkdir -p "$HELD/memories"
printf 'should-not-upload\n' > "$HELD/memories/MEMORY.md"
(
  export HERMES_HOME="$HELD"
  export MEMORY_SYNC_URL="http://127.0.0.1:${SYNC_PORT}/hermes-sync"
  export MEMORY_SYNC_TOKEN="sync-token-should-not-log"
  python3 "$ROOT/memory_sync.py" pull >"$WORK/held-pull.out" 2>"$WORK/held-pull.err"
  python3 "$ROOT/memory_sync.py" push >"$WORK/held-push.out" 2>"$WORK/held-push.err"
)
grep -q "pull apply failed" "$WORK/held-pull.out"
grep -q "push skipped" "$WORK/held-push.out"
test ! -e "$HELD/.memory-sync-ready"
test "$(cat "$HELD/memories/MEMORY.md")" = "should-not-upload"
python3 - "$SYNC_PORT" <<'PY'
import gzip, sys, urllib.request
req = urllib.request.Request(
    f"http://127.0.0.1:{sys.argv[1]}/hermes-sync/snapshot",
    headers={"Authorization": "Bearer sync-token-should-not-log"},
)
with urllib.request.urlopen(req, timeout=5) as resp:
    body = resp.read()
assert b"should-not-upload" not in gzip.decompress(body)
print("failed restore did not upload local memory")
PY

kill "$SYNC_SRV_PID" 2>/dev/null || true
wait "$SYNC_SRV_PID" 2>/dev/null || true
SYNC_SRV_PID=""

echo "== 2c. SIGTERM pushes a snapshot after Hermes stops =="
mkdir -p "$WORK/fakebin"
cat > "$WORK/fakebin/hermes" <<'EOF'
#!/bin/bash
trap 'exit 0' TERM INT
sleep 120
EOF
chmod +x "$WORK/fakebin/hermes"
python3 - "$WORK/shut.port" <<'PYSRV' &
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
port_file = Path(sys.argv[1])
store = {"body": None}

class H(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def _ok(self):
        path = self.path.split("?", 1)[0].rstrip("/")
        return path == "/hermes-sync/snapshot" and self.headers.get("Authorization") == "Bearer sync-token-should-not-log"
    def do_GET(self):
        if not self._ok() or store["body"] is None:
            self.send_error(404)
            return
        body = store["body"]
        self.send_response(200)
        self.send_header("Content-Type", "application/gzip")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_PUT(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        if not self._ok():
            self.send_error(401)
            return
        store["body"] = body
        self.send_response(204)
        self.end_headers()

httpd = ThreadingHTTPServer(("127.0.0.1", 0), H)
port_file.write_text(str(httpd.server_address[1]))
httpd.serve_forever()
PYSRV
SHUT_SRV_PID=$!
for _i in $(seq 1 50); do
  [[ -s "$WORK/shut.port" ]] && break
  sleep 0.05
done
SHUT_PORT="$(cat "$WORK/shut.port")"
HEALTH_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
SHUT_HOME="$WORK/shut-home"
mkdir -p "$SHUT_HOME"
# Prefix the env so the parent's HERMES_SETUP_ONLY=1 does not skip the gateway.
# EP_PID must be entrypoint itself so SIGTERM hits its trap.
env -u HERMES_SETUP_ONLY \
  PATH="$WORK/fakebin:${PATH}" \
  HOME="$SHUT_HOME" \
  HERMES_HOME="$SHUT_HOME/.hermes" \
  TELEGRAM_BOT_TOKEN="dummy-token-do-not-use" \
  TELEGRAM_ALLOWED_USERS="111111111" \
  TELEGRAM_WEBHOOK_URL="https://example.invalid/telegram" \
  TELEGRAM_WEBHOOK_SECRET="abc" \
  PORT="$HEALTH_PORT" \
  MEMORY_SYNC_URL="http://127.0.0.1:${SHUT_PORT}/hermes-sync" \
  MEMORY_SYNC_TOKEN="sync-token-should-not-log" \
  MEMORY_SYNC_INTERVAL_SECONDS=3600 \
  "$ROOT/entrypoint.sh" >"$WORK/shut.out" 2>"$WORK/shut.err" &
EP_PID=$!
for _i in $(seq 1 50); do
  grep -q "push loop" "$WORK/shut.out" && break
  sleep 0.1
done
grep -q "push loop" "$WORK/shut.out"
mkdir -p "$SHUT_HOME/.hermes/memories"
printf 'shutdown-memory\n' > "$SHUT_HOME/.hermes/memories/MEMORY.md"
kill -TERM "$EP_PID"
for _i in $(seq 1 80); do
  kill -0 "$EP_PID" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$EP_PID" 2>/dev/null; then
  echo "entrypoint did not exit on SIGTERM" >&2
  exit 1
fi
wait "$EP_PID" 2>/dev/null || true
EP_PID=""
if grep -F "sync-token-should-not-log" "$WORK/shut.out" "$WORK/shut.err"; then
  echo "shutdown path logged the bearer token" >&2
  exit 1
fi
python3 - "$SHUT_PORT" <<'PY'
import gzip, io, sys, tarfile, urllib.request
port = sys.argv[1]
req = urllib.request.Request(
    f"http://127.0.0.1:{port}/hermes-sync/snapshot",
    headers={"Authorization": "Bearer sync-token-should-not-log"},
)
with urllib.request.urlopen(req, timeout=5) as resp:
    data = resp.read()
with tarfile.open(fileobj=io.BytesIO(gzip.decompress(data)), mode="r:") as tar:
    names = [m.name for m in tar.getmembers()]
    mem = [m for m in tar.getmembers() if m.name == "memories/MEMORY.md"]
    assert mem, names
    assert tar.extractfile(mem[0]).read() == b"shutdown-memory\n"
    assert "config.yaml" not in names and ".env" not in names and "auth.json" not in names
print("SIGTERM push stored memories/MEMORY.md and no secrets")
PY
kill "$SHUT_SRV_PID" 2>/dev/null || true
wait "$SHUT_SRV_PID" 2>/dev/null || true
SHUT_SRV_PID=""

echo "== 3. hermes config parse (local v0.23.4 binary, isolated HERMES_HOME) =="
# Reuse the setup-only home from step 1. Do not start the gateway.
python3 - "$HERMES_HOME/config.yaml" <<'PY'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
assert "_config_version: 55" in text
assert "nvidia/nemotron-3-ultra-550b-a55b:free" in text
assert re.search(r"^  provider: openrouter$", text, re.M)
assert "ollama-local" not in text
assert "11434" not in text
assert "nvidia/nemotron-3.5-lightning:free" in text
assert "gpt-6-luna" in text
assert "openai-codex" in text
assert "providers:" in text
assert "azure-llm:" in text
assert "azure-llm-fast" not in text
assert "aurum-4b" not in text
assert re.search(r"^  provider: holographic$", text, re.M)
assert "db_path: $HERMES_HOME/memories/holographic.db" in text
assert "qwen3-8b-heretic" in text
assert "key_env: AZURE_LLM_KEY" in text
assert "${AZURE_LLM_KEY}" not in text
assert "api_key:" not in text  # this HERMES_HOME had no AZURE_LLM_KEY
assert "ablation-llm-jf.belgiumcentral.cloudapp.azure.com" in text
assert re.search(r"^stt:\n  enabled: false$", text, re.M)
assert "tool_use_enforcement: auto" in text
assert "execution_guidance: auto" in text
assert "task_completion_guidance: true" in text
assert "parallel_tool_call_guidance: true" in text
assert "tool_use_enforcement: false" not in text
lines = text.splitlines()
start = next(i for i, line in enumerate(lines) if line.strip() == "telegram:") + 1
items = []
for line in lines[start:]:
    if not line.startswith("    - "):
        break
    items.append(line[6:])
assert items == [
    "web", "memory", "file", "terminal", "skills", "session_search", "todo", "clarify",
], items
print("config assertions OK (no ollama, aliases present, key_env only, fuller telegram toolsets)")
PY

if [[ -x /home/box/.local/bin/hermes ]]; then
/home/box/.local/bin/hermes config get model.default
/home/box/.local/bin/hermes config get model.provider
/home/box/.local/bin/hermes config get model.base_url
/home/box/.local/bin/hermes config get model_aliases.codex.model
/home/box/.local/bin/hermes config get model_aliases.codex.provider
/home/box/.local/bin/hermes config get model_aliases.lightning.model
/home/box/.local/bin/hermes config get model_aliases.uncensored.provider
/home/box/.local/bin/hermes config get model_aliases.heretic.provider
/home/box/.local/bin/hermes config get model_aliases.nemotron.provider
else
  echo "hermes binary not on this machine; skipped config get"
fi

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
if [[ "$GATEWAY_AT_START" -eq 1 ]]; then
  pgrep -f "hermes.*gateway run" >/dev/null
  echo "live hermes gateway still running"
else
  echo "no live hermes gateway was running at start"
fi

echo
echo "SMOKE TEST PASSED"
echo "Docker was not available; image was not built."
echo "Did not start hermes gateway in webhook mode (would call Telegram setWebhook)."
