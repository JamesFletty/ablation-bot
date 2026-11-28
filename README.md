# @Ablation_bot — Render package (Hermes Agent v0.23.4)

Deployable bundle for running the Telegram bot `@Ablation_bot` as a **Render free web service** (512 MB RAM, ephemeral disk) in **webhook mode**, with OpenRouter as the default model provider.

This directory is meant to become a **public GitHub repo with no secrets**. Do not commit `.env`, `auth.json`, or the output of `print-env-values.sh`.

## What is in here

| File | Purpose |
| --- | --- |
| `Dockerfile` | Python 3.14 slim image; shallow-clones git tag `v0.23.4` and `uv sync --extra telegram --frozen` (wheels/sdists are blocked; 0.23.4 is **not** on PyPI). Official `nousresearch/hermes-agent:v0.23.4` is ~1.15 GB compressed, too big for Render free. |
| `entrypoint.sh` | Writes `~/.hermes/config.yaml`, decodes `HERMES_AUTH_JSON_B64` → `auth.json`, writes `.env`, starts the proxy + `hermes gateway run` |
| `health_proxy.py` | Listens on `$PORT`. `GET /health` returns 200. `/telegram` is proxied to Hermes |
| `config.yaml` | Default model OpenRouter `nvidia/nemotron-3-ultra-550b-a55b:free`; `/model uncensored` and `/model heretic` point at the Azure llama.cpp server (`key_env: AZURE_LLM_KEY`); aliases `codex`, `lightning`, `nemotron`; no Ollama |
| `render-env.txt` | Env var **names** to set on Render |
| `print-env-values.sh` | Emits values for pasting into Render (write to a 600 file; do not print in a chat log) |
| `render.yaml` | Optional Render Blueprint (Free web service, health check `/health`) |
| `smoke-test.sh` | Isolated checks that never talk to Telegram and never touch the live local gateway |

## Health endpoint

Hermes v0.23.4's Telegram webhook server (python-telegram-bot `start_webhook`) listens only on the webhook path and does **not** serve `GET /health`. The entrypoint therefore binds a tiny stdlib proxy on `$PORT`:

- `GET /health`, `GET /healthz`, and `GET /` → **200** JSON `{"status":"ok",...}` (UptimeRobot can ping `/health`)
- `POST /telegram` → forwarded to Hermes on `127.0.0.1:8081` (including `X-Telegram-Bot-Api-Secret-Token`)

Hermes itself is started with `TELEGRAM_WEBHOOK_PORT=8081` and `TELEGRAM_WEBHOOK_HOST=127.0.0.1`. The public URL remains `https://<app>.onrender.com/telegram`.

Startup log line to look for: `[telegram] Connected to Telegram (webhook mode)`.

## Recommended deploy route (no credit card)

**Public GitHub repo + Render free Docker web service.** The GitHub connector is signed in as [JamesFletty](https://github.com/JamesFletty). Proposed repo name (not created yet): **`ablation-bot`** → `https://github.com/JamesFletty/ablation-bot`.

Why this over a prebuilt GHCR/Docker Hub image:

- Render's free tier deploys from a GitHub repo with no card ([Render free docs](https://render.com/docs/free)).
- This box has no Docker daemon, so a prebuilt image cannot be built or pushed from here.
- The repo contains only the Dockerfile and templates — secrets go in Render's env UI.

### After the repo exists

1. In Render: **New → Web Service** → connect `JamesFletty/ablation-bot` → runtime **Docker** → plan **Free**.
2. Run `print-env-values.sh --out /tmp/render-env-values.txt` on the box and paste the values into Render env vars (see `render-env.txt` for names).
3. Deploy. If `TELEGRAM_WEBHOOK_URL` is left unset, the entrypoint sets it to `https://$RENDER_EXTERNAL_HOSTNAME/telegram`.
4. Add an UptimeRobot HTTP(s) monitor every 5 minutes to `https://<service>.onrender.com/health` so the free instance does not sleep.
5. **Stop the local polling gateway on this box only after** the Render service shows `[telegram] Connected to Telegram (webhook mode)`. Running both will fight over the same bot token (webhook registration steals polling).

## Env vars

Required on Render:

- `TELEGRAM_BOT_TOKEN`
- `TELEGRAM_ALLOWED_USERS`
- `TELEGRAM_WEBHOOK_SECRET` (`openssl rand -hex 32`; the print script reuses or creates `~/.hermes/render-webhook-secret`)
- `OPENROUTER_API_KEY`
- `HERMES_AUTH_JSON_B64` (base64 of `~/.hermes/auth.json` for `/model codex`)

Optional: `TELEGRAM_WEBHOOK_URL`. Optional: `AZURE_LLM_KEY` (API key for the self-hosted Qwen3-8B-heretic server). If it is unset the bot still starts and the default OpenRouter model still works; `/model uncensored` will not. Render itself sets `PORT`, `RENDER_EXTERNAL_URL`, and `RENDER_EXTERNAL_HOSTNAME`.

## Models

- Default / `/model nemotron` → `nvidia/nemotron-3-ultra-550b-a55b:free` via OpenRouter
- `/model uncensored` / `/model heretic` → `qwen3-8b-heretic` on the Azure llama.cpp server (`providers.azure-llm`, key from `AZURE_LLM_KEY`)
- `/model lightning` → `nvidia/nemotron-3.5-lightning:free` via OpenRouter
- `/model codex` → `gpt-6-luna` via `openai-codex` OAuth (`auth.json`)

## Caveats

- Render free disk is ephemeral: chat history, SQLite, and memories vanish on sleep, restart, or redeploy. Secrets must live in env vars.
- 512 MB is tight. Speech-to-text is disabled in this config; do not expect heavy browser/tool workloads to stay resident.
- OpenRouter free models have daily request caps. Codex depends on a still-valid OAuth blob; if it expires, refresh login locally and update `HERMES_AUTH_JSON_B64`.
- Hermes 0.23.4 is installed from a shallow clone of `github.com/NousResearch/hermes-agent` at tag `v0.23.4` plus `uv sync --extra telegram --frozen`. A plain `pip install` from git is rejected (wheel/sdist builds are blocked). PyPI only has up to 0.19.0. The official Docker image exists but is ~1.15 GB compressed, so this repo builds a leaner image. Core deps require **Python 3.14**.
