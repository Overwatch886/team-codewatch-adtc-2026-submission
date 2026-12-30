#!/bin/bash
# ==============================================================================
# 6 GB System RAM Memory Limiter Launcher
# ==============================================================================
# - Activates the project virtual environment
# - Sets memory-bounded llama-server and ColBERT parameters
# - Enforces 6 GB system RAM ceiling using Linux systemd cgroups (if available)
#   → Typical operation: ~3.5 GB | Peak: ~4.5 GB (leaves headroom for resident model)
# ==============================================================================

set -e

WORKSPACE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="$WORKSPACE_DIR/venv"

cd "$WORKSPACE_DIR"

# Activate virtual environment
if [ -f "$VENV_DIR/bin/activate" ]; then
    echo "[Launcher] Activating virtual environment: $VENV_DIR"
    source "$VENV_DIR/bin/activate"
else
    echo "[Launcher] WARNING: Virtual environment not found at $VENV_DIR — using system Python."
fi

# --- Memory Budget Configuration ---
# RAM Budget: 6 GB total
#   Python Server + FastAPI:           ~120 MB
#   ColBERT (mmap'd):                  ~250 MB
#   Resident LLM (Granite 4.0 H Tiny): ~3.75 GB
#   KV Cache (4096 ctx):               ~280 MB
#   Buffer:                            ~600 MB
#   ──────────────────────────────────────────
#   Typical peak:                      ~4.50 GB  ✓ (Well within 6 GB cap)

export PYTHONUNBUFFERED="1"
export LLAMA_CTX_SIZE="8192"
export LLAMA_CTX_SIZE_GRANITE="8192"
export LLAMA_BATCH_SIZE="2048"
export LLAMA_UBATCH_SIZE="512"
# LLAMA_THREADS is auto-detected by orchestrator_server (half physical cores for GPU, all physical cores for CPU)
export LLAMA_HTTP_THREADS="2"
export LLAMA_CACHE_RAM="64"
export LLAMA_CTK="q8_0"
export LLAMA_CTV="q8_0"

# ── Unified model gateway ─────────────────────────────────────────────────────
# The Code Persona no longer spawns its own llama-server. It uses the shared,
# already-loaded model behind LiteLLM on :4000 (Windows host via mirrored WSL).
export LLM_GATEWAY_URL="${LLM_GATEWAY_URL:-http://127.0.0.1:4000}"
export LLAMA_ROUTER_URL="${LLAMA_ROUTER_URL:-http://127.0.0.1:8090}"
export PERSONA_MANAGE_LLAMA="${PERSONA_MANAGE_LLAMA:-0}"
export STT_BACKEND="${STT_BACKEND:-gateway}"
export STT_GATEWAY_MODEL="${STT_GATEWAY_MODEL:-parakeet}"
# Windows host metrics bridge (RAM / GPU / llama working set).
export HOST_METRICS_URL="${HOST_METRICS_URL:-http://127.0.0.1:8083/api/host_metrics}"

# Reuse the LiteLLM master key without committing the secret to the repo.
_LITELLM_ENV="/mnt/c/Users/israelolawuyi.OVERWATCH886/litellm/.env"
if [ -f "$_LITELLM_ENV" ]; then
    export LITELLM_MASTER_KEY="$(grep -E '^LITELLM_MASTER_KEY=' "$_LITELLM_ENV" | head -1 | cut -d= -f2- | tr -d '\r')"
fi
export LLM_GATEWAY_KEY="${LLM_GATEWAY_KEY:-$LITELLM_MASTER_KEY}"

export COLBERT_BATCH_SIZE="1000"
export COLBERT_THREADS="4"
export COLBERT_CHUNK_SIZE="1500"
export COLBERT_CHUNK_OVERLAP="200"

# ── Orchestrator port (Web UI + /v1 API) ────────────────────────────────────
# Default 8095 (8085 is often held on Windows by a stale WSL portproxy rule).
# Override with e.g. `ORCHESTRATOR_PORT=8095 ./start.sh`.
export ORCHESTRATOR_PORT="${ORCHESTRATOR_PORT:-8095}"

LOG_DIR="$WORKSPACE_DIR/logs"
mkdir -p "$LOG_DIR"
PORT_FILE="$LOG_DIR/orchestrator.port"
rm -f "$PORT_FILE"

PYTHON_BIN="$(command -v python3 || true)"

# True bind probe — unlike `fuser`, this also detects a port held on the
# Windows side under WSL mirrored networking (e.g. a stale `netsh portproxy`).
port_is_free() {
    [ -n "$PYTHON_BIN" ] || return 0
    "$PYTHON_BIN" - "$1" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("0.0.0.0", int(sys.argv[1])))
except OSError:
    sys.exit(1)
finally:
    s.close()
PY
}

# Preflight: never die with a bare "address already in use". A previous run
# that was killed uncleanly leaves the port held; reclaim it automatically if
# it is (and only if it is) a stale orchestrator_server.py. If something else
# holds the port (e.g. a leftover Windows portproxy), pick the next free port.
if ! port_is_free "$ORCHESTRATOR_PORT"; then
    echo "[Preflight] Port ${ORCHESTRATOR_PORT} is in use — inspecting holder(s)..."
    _killed=0
    for _pid in $(fuser "${ORCHESTRATOR_PORT}/tcp" 2>/dev/null || true); do
        _cmd="$(tr '\0' ' ' < "/proc/${_pid}/cmdline" 2>/dev/null || true)"
        case "$_cmd" in
            *orchestrator_server.py*)
                echo "[Preflight]   PID ${_pid} is a stale orchestrator — terminating."
                kill "$_pid" 2>/dev/null || true; _killed=1 ;;
            *)
                echo "[Preflight]   PID ${_pid} holds the port but is NOT the orchestrator:"
                echo "                ${_cmd:0:100}" ;;
        esac
    done
    if [ "$_killed" = "1" ]; then
        sleep 1
        _left="$(fuser "${ORCHESTRATOR_PORT}/tcp" 2>/dev/null || true)"
        if [ -n "$_left" ]; then
            kill -9 $_left 2>/dev/null || true
            sleep 1
        fi
    fi
    if port_is_free "$ORCHESTRATOR_PORT"; then
        echo "[Preflight] ✓ Reclaimed port ${ORCHESTRATOR_PORT}."
    else
        echo "[Preflight] ✗ Port ${ORCHESTRATOR_PORT} is still held by another process or a"
        echo "            stale Windows WSL portproxy rule (check: netsh interface portproxy show all)."
        _start_port="$ORCHESTRATOR_PORT"
        for _candidate in $(seq $((_start_port + 1)) $((_start_port + 10))); do
            if port_is_free "$_candidate"; then
                ORCHESTRATOR_PORT="$_candidate"
                export ORCHESTRATOR_PORT
                echo "[Preflight] ✓ Switching to free port ${ORCHESTRATOR_PORT} (was ${_start_port})."
                break
            fi
        done
        if ! port_is_free "$ORCHESTRATOR_PORT"; then
            echo "[Preflight] ✗ No free port found in range ${_start_port}-$((_start_port + 10))."
            echo "            Clear the stale relay in an elevated PowerShell:"
            echo "              netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=${_start_port}"
            echo "            Or choose another port explicitly:  ORCHESTRATOR_PORT=8095 ./start.sh"
            exit 1
        fi
    fi
fi

echo "${ORCHESTRATOR_PORT}" > "$PORT_FILE"
echo "[Preflight] Using port ${ORCHESTRATOR_PORT} (recorded in ${PORT_FILE})."

echo "========================================================"
echo "🛡️  Launching Local Orchestrator under HARD 6 GB RAM Cap"
echo "========================================================"
echo "  ORCHESTRATOR_PORT = ${ORCHESTRATOR_PORT}"
echo "  LLAMA_CTX_SIZE   = 8192 (Granite 4.0 H Tiny)"
echo "  LLAMA_CACHE_RAM  = ${LLAMA_CACHE_RAM} MB"
echo "  COLBERT_THREADS  = ${COLBERT_THREADS}"
echo "========================================================"

if command -v systemd-run &> /dev/null; then
    echo "[Memory Enforcement] Using Linux systemd-run MemoryMax=6G MemoryHigh=5.5G..."
    exec systemd-run --scope --user -p MemoryMax=6G -p MemoryHigh=5.5G \
        env ORCHESTRATOR_PORT="$ORCHESTRATOR_PORT" \
        "$VENV_DIR/bin/python3" scripts/orchestrator_server.py
else
    echo "[Memory Enforcement] Using environment bounds only..."
    exec env ORCHESTRATOR_PORT="$ORCHESTRATOR_PORT" python3 scripts/orchestrator_server.py
fi
