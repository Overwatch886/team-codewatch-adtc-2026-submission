# RUNBOOK — Unified Local AI Stack (API + Startup)

One box, one entry point. The **Windows host owns every model and GPU**; the
**WSL "Code Persona"** is just another client of the gateway (plus its Web UI,
RAG, vision and voice tools).

```
                              ┌─────────────────────────────────────────┐
   OpenAI-compatible clients  │            WINDOWS HOST                 │
   (Code Persona, scripts,    │                                         │
    OpenWhispr, curl...)      │  :8090  llama.cpp router   (LLM GGUFs)  │
             │                │  :8081  parakeet-server    (ASR)        │
             └───────────────►│  :8082  audio_proxy        (ASR bridge) │
                              │  :8083  host_metrics       (RAM/GPU)    │
                              │  :4000  LiteLLM  ◄──── SINGLE ENTRY     │
                              └─────────────────────────────────────────┘
                                             ▲
                              mirrored networking (localhost is shared)
                                             │
                              ┌─────────────────────────────────────────┐
                              │        WSL UBUNTU (Code Persona)        │
                              │  :8095  Persona FastAPI + Web UI        │
                              └─────────────────────────────────────────┘
```

## 1. Port map

| Port  | Service                     | Owner    | Purpose                                  |
|-------|-----------------------------|----------|------------------------------------------|
| 8080  | llama.cpp `--router`        | Windows  | Serves all LLM GGUFs, loads on demand    |
| 8081  | parakeet-server             | Windows  | Speech-to-text backend                   |
| 8082  | audio_proxy                 | Windows  | OpenAI `/v1/audio/*` → Parakeet bridge   |
| 8083  | host_metrics.py             | Windows  | RAM / GPU / model stats for the UI       |
| 4000  | **LiteLLM gateway**         | Windows  | **The one address clients should use**   |
| 8095  | Persona FastAPI + Web UI    | WSL      | Code Persona (`ORCHESTRATOR_PORT`)       |

## 2. Startup (order matters)

### Windows — start the model side first
```bat
:: Router (:8090) + metrics bridge (:8083) + LiteLLM (:4000)
C:\developer\scripts\start_stack.bat

:: Speech-to-text — pick ONE (starts :8081 + :8082). Optional.
C:\developer\scripts\run_parakeet_tdt.bat
:: or
C:\developer\scripts\run_parakeet_nemotron.bat
```
`start_stack.bat` opens each service in its own window, so you can watch logs.

### WSL — start the Persona / Web UI
```bash
cd ~/team-codewatch-adtc-2026-submission
./start.sh              # → execs run_6gb_bounded_server.sh
# or run it directly:
./run_6gb_bounded_server.sh
```
Then open **http://localhost:8095** (the launcher records the active port in
`logs/orchestrator.port` and switches to the next free port if 8095 is busy).

`run_6gb_bounded_server.sh` exports the gateway wiring for you
(`LLM_GATEWAY_URL=http://127.0.0.1:4000`, `STT_BACKEND=gateway`,
`HOST_METRICS_URL=http://127.0.0.1:8083/api/host_metrics`, `PERSONA_MANAGE_LLAMA=0`).

### Health checks
```bash
curl http://127.0.0.1:4000/health/liveliness          # LiteLLM: "I'm alive!"
curl http://127.0.0.1:8090/v1/models                   # router + model states
curl http://127.0.0.1:8083/health                       # metrics bridge
curl http://127.0.0.1:8095/api/metrics                  # persona metrics
```

> **Important:** do **not** run `C:\developer\scripts\run_granite.bat` while the
> router is up — that would start a *second* llama-server and reintroduce port
> conflicts. In the unified setup the router owns model loading.

## 3. The single entry point — LiteLLM on `:4000`

Everything OpenAI-compatible goes here. Auth is required:
```
Authorization: Bearer <LITELLM_MASTER_KEY>
```
(the key lives in `%USERPROFILE%\litellm\.env`).

### Models exposed

| Model name         | Backend                                   | Notes                                   |
|--------------------|-------------------------------------------|-----------------------------------------|
| `granite-4.0-h-tiny` | router :8090 → `granite-4.0-h-tiny`     | **Main local LLM** (~3.94 GiB, 128k ctx)|
| `granite-local`    | same as above (legacy alias)              |                                         |
| `granite-4.1-3b`   | router :8090 → `granite-4.1-3b`           | Second local model (32k ctx)            |
| `parakeet`         | audio_proxy :8082 → Parakeet              | Speech-to-text (`audio_transcription`)  |
| `free-main`        | Groq cloud                                | First cloud fallback                    |
| `gemini-fallback`  | Google Gemini                             | Second cloud fallback                   |

Fallbacks: `granite-4.0-h-tiny → free-main → gemini-fallback`. So if the local
model is unreachable, a request still succeeds — from the cloud. If you must
guarantee *local only*, check the response has **no `x_groq` field** and
`model == "granite-4.0-h-tiny"`.

### Examples
```bash
KEY=...   # LITELLM_MASTER_KEY from %USERPROFILE%\litellm\.env
BASE=http://127.0.0.1:4000

# List models
curl $BASE/v1/models -H "Authorization: Bearer $KEY"

# Chat (local Granite)
curl $BASE/v1/chat/completions -H "Authorization: Bearer $KEY" \
  -H "Content-Type: application/json" -d '{
    "model": "granite-4.0-h-tiny",
    "messages": [{"role":"user","content":"Explain mmap in one sentence."}],
    "max_tokens": 200, "temperature": 0.2 }'

# Strict GBNF grammar (llama.cpp-only params must go in extra_body)
curl $BASE/v1/chat/completions -H "Authorization: Bearer $KEY" \
  -H "Content-Type: application/json" -d '{
    "model": "granite-4.0-h-tiny",
    "messages": [{"role":"user","content":"Pick: yes or no"}],
    "extra_body": {"grammar": "root ::= \"yes\" | \"no\""} }'

# Speech-to-text (Parakeet, via the gateway)
curl $BASE/v1/audio/transcriptions -H "Authorization: Bearer $KEY" \
  -F model=parakeet -F file=@sample.wav
```

> **Why `extra_body`?** LiteLLM runs with `drop_params: true` and only knows
> OpenAI params. llama.cpp-only keys (`grammar`, `repeat_penalty`, `top_k`,
> `min_p`, `seed`, …) would be stripped if sent at the top level; `extra_body`
> is forwarded verbatim (verified).

> The router **unloads the model when idle** and reloads on the next request
> (~5 s). Seeing the model as `"unloaded"` is normal and not an error.

## 4. Persona / Web UI API (`:8095`)

| Method & path                 | What it does                                            |
|-------------------------------|---------------------------------------------------------|
| `GET  /`                      | Web UI (chat + live memory panel)                       |
| `POST /v1/chat/completions`   | OpenAI-compatible; runs the Socratic/fast-ship pipeline |
| `GET  /v1/models`, `/models`  | Proxies the gateway's model list                        |
| `GET  /api/metrics`           | RAM/GPU breakdown (host-aware, see §5)                  |
| `GET  /api/settings`          | Read runtime settings                                   |
| `POST /api/settings`          | Update runtime settings                                 |
| `POST /api/switch-model`      | `{"model":"fast_ship"\|"socratic_study"}`               |
| `POST /set_session_mode`      | `{"mode":"fast_ship"\|"socratic_study"}`                |
| `POST /v1/audio/transcriptions` | STT — forwards to the gateway (`model=parakeet`)      |
| `POST /v1/audio/speech`       | TTS (Kokoro)                                            |

```bash
# Persona chat
curl http://localhost:8095/v1/chat/completions -H "Content-Type: application/json" \
  -d '{"model":"granite-4.0-h-tiny","messages":[{"role":"user","content":"hi"}]}'

# Switch study mode + read metrics
curl -X POST http://localhost:8095/set_session_mode \
  -H "Content-Type: application/json" -d '{"mode":"fast_ship"}'
curl http://localhost:8095/api/metrics
```

## 5. Metrics (`:8083` bridge + `/api/metrics`)

Because the model runs on **Windows**, WSL's `/proc` can't see it. A small
bridge (`C:\developer\scripts\host_metrics.py`) reports the truth:

```bash
curl http://127.0.0.1:8083/api/host_metrics
# { "gpu": {"name":"AMD Radeon(TM) Graphics","shared_mb":5111,"util_pct":10.3,...},
#   "ram": {"total_gb":15.33,"used_gb":14.93,...},
#   "llama": { "model": {"name":"Granite 4.0 H-Tiny","disk_gb":3.94,...}, ... } }
```

`/api/metrics` on the persona merges this in automatically. When the model is
remote the response carries:
- `model_remote: true`
- `total_gb` / `used_gb` / `available_gb` — **host** RAM, not WSL's
- `gpu_util_pct`, `gpu_name` — adapter-level (per-process GPU counters are zero
  on this AMD APU, so adapter totals are used)
- `breakdown.granite_gpu_mb` — model resident in iGPU shared memory
- `breakdown.model_name`, `breakdown.model_disk_gb`

The Web UI shows this as the "Active Model Memory" bar + a **GPU Compute** row.

## 6. Model inventory

**Windows** `C:\developer\models` (owned by the router):

| File | Alias (router id) | Context |
|------|-------------------|---------|
| `granite-4.0-h-tiny-Q4_K_M.gguf` (3.94 GiB) | `granite-4.0-h-tiny` | 131072 |
| `granite-4.1-3b-Q4_K_M.gguf` (2.0 GiB)      | `granite-4.1-3b`      | 32768  |
| `tdt-0.6b-v2-q5_k.gguf`                     | (ASR)                 | —      |
| `nemotron-3.5-asr-streaming-0.6b-q5_k.gguf` | (ASR)                 | —      |

Router presets (`presets.ini`, global): `ngl=99`, `load-mode=mmap+mlock`,
`threads=6`, `jinja=true`, `ctk/ctv=q4_0`.

## 7. Common recipes

- **Just talk to a local model:** `POST :4000` with `model=granite-4.0-h-tiny`.
- **Use the second model:** same call, `model=granite-4.1-3b` (router swaps).
- **Speech-to-text:** `POST :4000/v1/audio/transcriptions`, `model=parakeet`.
- **Force a cloud answer:** `model=free-main` (Groq) or `model=gemini-fallback`.
- **Debug the router directly (bypass LiteLLM):** `curl :8090/v1/models`,
  `POST :8090/v1/chat/completions` with the *exact* router id.
- **Point any OpenAI tool at the stack:** base URL `http://localhost:4000/v1`,
  API key = `LITELLM_MASTER_KEY`.

## 8. Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| Port busy / `[Errno 98] ... address already in use` | A previous persona run, another app, or a stale Windows WSL portproxy rule holds the port | The launcher probe-tests the port (catching Windows-side holders even under WSL mirrored networking), kills a stale `orchestrator_server.py`, and otherwise auto-picks the next free port in `logs/orchestrator.port`. To clear a stale relay: check `netsh interface portproxy show all`, then in an elevated PowerShell run `netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=8085`. A **Windows reboot** or `wsl --shutdown` also clears it. |
| WSL can't reach `:4000` / `:8083` (timeouts) | WSL is in NAT mode; it can't see Windows services | Apply `.wslconfig` (`networkingMode=mirrored`) then **reboot** or `wsl --shutdown`. Verify: from WSL `curl http://127.0.0.1:4000/health/liveliness`. |
| LiteLLM crashes on startup with `UnicodeEncodeError: 'charmap'` | cp1252 console | Already fixed in `run_litellm.bat` (`PYTHONUTF8=1`). |
| GPU memory shows 0 / per-process zeros | AMD APU has no per-process VRAM counters | Use adapter-level `GPU Adapter Memory` (the bridge already does). |
| Model shows `"unloaded"` in `/v1/models` | Router idles models out | Normal — the next request reloads it (~5 s). |
| Answer looks "cloudy" / unexpected model name | LiteLLM fell back to Groq/Gemini | Check the response for `x_groq`; ensure the router is up and the model id matches. |

## 9. Do NOT

- ❌ Re-run `install.sh` — step 6 calls `download_models.sh` and will re-pull
  large weights (including a 3.5 GB file you no longer need).
- ❌ Start `run_granite.bat` alongside the router — duplicate llama-server, port clash.
- ❌ Change the router's model ids without updating `litellm/config.yaml`
  (the two must match exactly, e.g. `granite-4.0-h-tiny`).

## 10. Legacy / rollback

To go back to the persona owning its own llama-server on `:8081`:
```bash
PERSONA_MANAGE_LLAMA=1 LLAMA_SERVER_PORT=8081 ./run_6gb_bounded_server.sh
```
In that mode the persona spawns/kills llama-server itself and ignores the
gateway. Everything else (Web UI, RAG, vision, voice) is unchanged.
