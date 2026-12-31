# Unified Model Setup — LiteLLM single entry point

This document describes how the **Code Persona** (WSL) reaches every AI model
(LLM, speech-to-text, cloud fallbacks) through **one** endpoint: the LiteLLM
gateway running on the Windows host.

```
                         ┌─────────────────────────── Windows host ───────────────────────────┐
                         │                                                                     │
  WSL (Ubuntu-22.04)     │   :8090  llama.cpp router   (granite-4.0 GGUF, owns model loading)  │
  ┌──────────────────┐   │   :8081  parakeet-server    (ASR)                                    │
  │ orchestrator/Web │   │   :8082  audio_proxy        (ASR bridge)                             │
  │ UI  :8095        │──▶│   :4000  LiteLLM gateway    ◀── single entry point                   │
  └──────────────────┘   │            ├── granite-4.0-h-tiny → router:8090                      │
   via mirrored          │            ├── parakeet           → audio_proxy:8082                  │
   localhost             │            └── cloud fallbacks    → groq / gemini                    │
                         └─────────────────────────────────────────────────────────────────────┘
```

Key outcome: the Persona **no longer spawns its own `llama-server`** and no
longer hard-codes port `8081`, so it can never clash with Parakeet and never
forces a reload of an already-loaded model.

---

## Port map

| Port | Owner            | Purpose                                            |
|------|------------------|----------------------------------------------------|
| 4000 | LiteLLM          | **Single entry point** for all model calls         |
| 8080 | llama.cpp router | Loads/serves local GGUF LLMs (granite-4.0, …)      |
| 8081 | parakeet-server  | Speech-to-text (ASR)                               |
| 8082 | audio_proxy      | OpenAI-compatible ASR bridge (`/v1/audio/...`)     |
| 8095 | Persona (WSL)    | FastAPI orchestrator + Web UI                      |

---

## One-time setup (Windows)

### 1. Enable mirrored WSL networking

By default WSL cannot reach Windows-hosted services (they bind to
`127.0.0.1` on the Windows side). Mirrored networking shares `localhost`
in both directions.

`C:\Users\<you>\.wslconfig` (already created):

```ini
[wsl2]
networkingMode=mirrored
dnsTunneling=true
autoProxy=true
```

Apply it (⚠️ restarts the distro — save any running Persona work first):

```powershell
wsl --shutdown
```

### 2. Start the Windows stack

```bat
C:\developer\scripts\start_stack.bat          :: router + LiteLLM
C:\developer\scripts\run_parakeet_tdt.bat     :: optional: ASR on :8081/:8082
```

Verify:

```powershell
curl http://127.0.0.1:4000/health/liveliness
curl -H "Authorization: Bearer %LITELLM_MASTER_KEY%" http://127.0.0.1:4000/v1/models
```

---

## Running the Persona (WSL)

```bash
cd ~/team-codewatch-adtc-2026-submission
./run_6gb_bounded_server.sh
```

That script exports the gateway configuration automatically. Relevant knobs:

| Variable            | Default                    | Meaning                                              |
|---------------------|----------------------------|------------------------------------------------------|
| `LLM_GATEWAY_URL`   | `http://127.0.0.1:4000`    | LiteLLM gateway                                      |
| `LLAMA_ROUTER_URL`  | `http://127.0.0.1:8090`    | router (metrics `/slots`, `/props` only)             |
| `PERSONA_MANAGE_LLAMA` | `0`                     | `1` = legacy: spawn a private llama-server           |
| `LLAMA_SERVER_PORT` | `8081`                     | only used when `PERSONA_MANAGE_LLAMA=1`              |
| `STT_BACKEND`       | `gateway`                  | `gateway` = forward ASR to LiteLLM→Parakeet          |
| `STT_GATEWAY_MODEL` | `parakeet`                 | LiteLLM model name for transcription                 |

`run_6gb_bounded_server.sh` reads `LITELLM_MASTER_KEY` from
`/mnt/c/Users/<you>/litellm/.env` so the secret is never committed.

---

## LiteLLM configuration

`C:\Users\<you>\litellm\config.yaml` exposes:

| Alias                | Backend                          | Mode                 |
|----------------------|----------------------------------|----------------------|
| `granite-4.0-h-tiny` | `openai/granite-4.0` @ :8090     | chat (local, primary)|
| `granite-local`      | same as above                    | chat                 |
| `granite-4.1-3b`     | `openai/granite-4.1-3b` @ :8090  | chat                 |
| `parakeet`           | `openai/whisper-1` @ :8082       | audio_transcription  |
| `free-main`          | Groq `qwen3-27b`                 | chat (cloud)         |
| `gemini-fallback`    | Gemini flash-lite                | chat (cloud)         |

Fallbacks: `granite-4.0-h-tiny` → `free-main` → `gemini-fallback`.

`drop_params: true` is set. llama.cpp-only parameters (`grammar`,
`repeat_penalty`, `top_k`, …) are sent by the Persona inside `extra_body`,
which LiteLLM forwards verbatim to the router (verified).

---

## Legacy / rollback mode

To restore the old behavior where the Persona manages its own llama-server:

```bash
PERSONA_MANAGE_LLAMA=1 LLAMA_SERVER_PORT=8081 ./run_6gb_bounded_server.sh
```

> In this mode the Persona will `fuser -k 8081/tcp` and load
> `model/granite/granite-4.0-h-tiny.i1-IQ4_XS.gguf`. **That file is currently
> missing** — the default gateway mode avoids the need to re-download it.

---

## Notes & caveats

- **No downloads required.** The gateway reuses the already-loaded
  `granite-4.0-h-tiny-Q4_K_M.gguf` on the router. The missing
  `granite-4.0-h-tiny.i1-IQ4_XS.gguf` (~3.5 GB) is *not* needed in gateway mode.
- **Do not re-run `install.sh`** unless you intend to re-download models
  (step 6 runs `download_models.sh`). The llama.cpp build is preserved by
  `.gitignore`, and `install.sh` skips rebuilds when the binary exists.
- **GPU/RAM metrics in the Web UI** may read 0 for the model, because the
  model process now lives on Windows and is not visible from WSL's `/proc`.
- LiteLLM needs UTF-8 on Windows (`PYTHONUTF8=1`), otherwise its banner
  crashes on the default cp1252 code page. `run_litellm.bat` sets this.
