#!/usr/bin/env bash
set -Eeuo pipefail

# DeepSeek V4 Flash on 4x RTX PRO 6000 (96 GB), without Docker.
#
# Usage:
#   ./dsv4-4pro6000.sh deploy   # install/update, then start (default)
#   ./dsv4-4pro6000.sh setup    # install/update only
#   ./dsv4-4pro6000.sh start
#   ./dsv4-4pro6000.sh stop
#   ./dsv4-4pro6000.sh restart
#   ./dsv4-4pro6000.sh status
#   ./dsv4-4pro6000.sh logs
#   ./dsv4-4pro6000.sh test
#
# Useful overrides:
#   DSV4_HOME=/persistent/path/deepseek-v4
#   CUDA_VISIBLE_DEVICES=0,1,2,3
#   VLLM_HOST=0.0.0.0 VLLM_PORT=8000    # default is loopback only; see below
#   GPU_MEMORY_UTILIZATION=0.95
#   MAX_MODEL_LEN=32768 MAX_NUM_SEQS=16 MAX_NUM_BATCHED_TOKENS=4096
#
# After validating the conservative defaults, TP4 can be tested with:
#   MAX_NUM_SEQS=32 MAX_NUM_BATCHED_TOKENS=8192 ./dsv4-4pro6000.sh restart

readonly MODEL="deepseek-ai/DeepSeek-V4-Flash-0731"
readonly TP_SIZE=4
readonly DEFAULT_GPU_LIST="0,1,2,3"
readonly DEEPGEMM_INSTALLER_URL="https://raw.githubusercontent.com/vllm-project/vllm/v0.25.0/tools/install_deepgemm.sh"
readonly DEEPGEMM_INSTALLER_SHA256="8fd6922982e029e479f4db1c7239ffc2cfd9d5cd782c45fe7268dc74ccf9dd90"
readonly DEEPGEMM_VERSION_PREFIX="2.5.0+a6b593d"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Vendored copy of the upstream installer, so setup does not depend on GitHub
# still serving that path. Checksummed the same way as a fresh download.
VENDORED_DEEPGEMM_INSTALLER="${SCRIPT_DIR}/install_deepgemm-vllm-0.25.sh"

DSV4_HOME="${DSV4_HOME:-$HOME/deepseek-v4}"
VENV="${DSV4_HOME}/.venv"
LOG_FILE="${DSV4_LOG_FILE:-${DSV4_HOME}/vllm-tp4.log}"
PID_FILE="${DSV4_PID_FILE:-${DSV4_HOME}/vllm-tp4.pid}"
# Loopback by default: the vLLM API is unauthenticated, so anything that can
# reach it bypasses the LiteLLM gateway's keys and rate limits. Expose the
# gateway (port 4000) instead of this port.
VLLM_HOST="${VLLM_HOST:-127.0.0.1}"
VLLM_PORT="${VLLM_PORT:-8000}"
GPU_MEMORY_UTILIZATION="${GPU_MEMORY_UTILIZATION:-0.95}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-32768}"
MAX_NUM_SEQS="${MAX_NUM_SEQS:-16}"
MAX_NUM_BATCHED_TOKENS="${MAX_NUM_BATCHED_TOKENS:-4096}"
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-$DEFAULT_GPU_LIST}"
export HF_HOME="${HF_HOME:-${DSV4_HOME}/cache/huggingface}"
export VLLM_CACHE_ROOT="${VLLM_CACHE_ROOT:-${DSV4_HOME}/cache/vllm}"
export FLASHINFER_WORKSPACE_BASE="${FLASHINFER_WORKSPACE_BASE:-${DSV4_HOME}/cache/flashinfer}"

say() { printf '[dsv4-tp4] %s\n' "$*"; }
warn() { printf '[dsv4-tp4] WARNING: %s\n' "$*" >&2; }
die() { printf '[dsv4-tp4] ERROR: %s\n' "$*" >&2; exit 1; }
trap 'die "command failed at line ${LINENO}"' ERR

need() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

ensure_uv() {
  if ! command -v uv >/dev/null 2>&1; then
    need curl
    say "Installing uv for the current user"
    curl -LsSf https://astral.sh/uv/install.sh | sh
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
  fi
  command -v uv >/dev/null 2>&1 || die "uv installation completed but uv is not on PATH"
}

activate_runtime() {
  [[ -x "${VENV}/bin/python" ]] || die "virtual environment missing; run '$0 setup' first"
  export VIRTUAL_ENV="$VENV"
  export PATH="${VENV}/bin:$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
  local site_packages
  site_packages="$(${VENV}/bin/python -c 'import site; print(site.getsitepackages()[0])')"
  export CUDA_HOME="${site_packages}/nvidia/cu13"
  export PATH="${CUDA_HOME}/bin:$PATH"
  export LD_LIBRARY_PATH="${CUDA_HOME}/lib:${LD_LIBRARY_PATH:-}"
  export FLASHINFER_DISABLE_VERSION_CHECK=1
}

preflight() {
  need nvidia-smi
  local gpu_count selected_count
  gpu_count="$(nvidia-smi -L | wc -l | tr -d ' ')"
  (( gpu_count >= TP_SIZE )) || die "need at least ${TP_SIZE} visible GPUs; nvidia-smi reports ${gpu_count}"
  selected_count="$(awk -F',' '{print NF}' <<<"$CUDA_VISIBLE_DEVICES")"
  (( selected_count >= TP_SIZE )) \
    || die "CUDA_VISIBLE_DEVICES selects ${selected_count} GPU(s), but TP${TP_SIZE} needs ${TP_SIZE}"

  if [[ -d /dev/shm ]]; then
    local shm_kb
    shm_kb="$(df -Pk /dev/shm | awk 'NR==2 {print $2}')"
    if [[ "$shm_kb" =~ ^[0-9]+$ ]] && (( shm_kb < 1048576 )); then
      warn "/dev/shm is smaller than 1 GiB; ask the outer container runtime to provide larger shared memory or host IPC"
    fi
  fi
}

hash_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "sha256sum or shasum is required"
  fi
}

setup_stack() {
  preflight
  need curl
  need git
  need gcc
  need g++
  mkdir -p "$DSV4_HOME" "$HF_HOME" "$VLLM_CACHE_ROOT" "$FLASHINFER_WORKSPACE_BASE"
  ensure_uv
  local uv_bin
  uv_bin="$(command -v uv)"

  say "Ensuring Python 3.12 and the virtual environment"
  "$uv_bin" python install 3.12
  if [[ ! -x "${VENV}/bin/python" ]]; then
    "$uv_bin" venv --python 3.12 --seed "$VENV"
  fi
  "${VENV}/bin/python" -c 'import sys; assert sys.version_info[:2] == (3, 12)' \
    || die "${VENV} is not Python 3.12; move it aside and rerun setup"

  export VIRTUAL_ENV="$VENV"
  export PATH="${VENV}/bin:$HOME/.local/bin:$HOME/.cargo/bin:$PATH"

  say "Installing vLLM 0.25.0 and DeepSeek V4 runtime dependencies"
  "$uv_bin" pip install --python "${VENV}/bin/python" "vllm==0.25.0"
  "$uv_bin" pip install --python "${VENV}/bin/python" --no-deps "flashinfer-python==0.6.14"
  "$uv_bin" pip install --python "${VENV}/bin/python" "socksio==1.0.0"

  say "Aligning the CUDA 13.0 JIT compiler and headers"
  "$uv_bin" pip install --python "${VENV}/bin/python" \
    "nvidia-cuda-cccl==13.0.85" \
    "nvidia-cuda-crt==13.0.88" \
    "nvidia-cuda-nvcc==13.0.88" \
    "nvidia-cuda-nvrtc==13.0.88" \
    "nvidia-cuda-runtime==13.0.96" \
    "nvidia-nvjitlink==13.0.88" \
    "nvidia-nvvm==13.0.88"

  activate_runtime
  [[ -d "${CUDA_HOME}/lib" ]] || die "CUDA wheel toolkit not found at ${CUDA_HOME}"
  ln -sfn libcudart.so.13 "${CUDA_HOME}/lib/libcudart.so"
  ln -sfn libnvrtc.so.13 "${CUDA_HOME}/lib/libnvrtc.so"
  if [[ ! -e "${CUDA_HOME}/lib64" && ! -L "${CUDA_HOME}/lib64" ]]; then
    ln -s lib "${CUDA_HOME}/lib64"
  fi

  if ! "${VENV}/bin/python" -c \
      "import importlib.metadata as m; assert m.version('deep-gemm').startswith('${DEEPGEMM_VERSION_PREFIX}')" \
      >/dev/null 2>&1; then
    local installer="${DSV4_HOME}/install_deepgemm-vllm-0.25.sh"
    if [[ -s "$VENDORED_DEEPGEMM_INSTALLER" ]]; then
      say "Building vLLM's pinned DeepGEMM from the vendored installer"
      cp "$VENDORED_DEEPGEMM_INSTALLER" "$installer"
    else
      say "Downloading and building vLLM's pinned DeepGEMM"
      curl -fL "$DEEPGEMM_INSTALLER_URL" -o "$installer"
    fi
    # Verified whichever way it arrived; a vendored file can be tampered with
    # just as a download can.
    [[ "$(hash_file "$installer")" == "$DEEPGEMM_INSTALLER_SHA256" ]] \
      || die "DeepGEMM installer checksum mismatch"
    bash "$installer" --cuda-version 13.0
  else
    say "Pinned DeepGEMM is already installed"
  fi

  say "Verifying versions"
  "${VENV}/bin/python" - <<'PY'
import importlib.metadata as metadata
import flashinfer
import torch
import vllm

assert torch.__version__.startswith("2.11.0"), torch.__version__
assert torch.version.cuda == "13.0", torch.version.cuda
assert vllm.__version__ == "0.25.0", vllm.__version__
assert flashinfer.__version__ == "0.6.14", flashinfer.__version__
assert metadata.version("deep-gemm").startswith("2.5.0+a6b593d")
print("torch", torch.__version__, "cuda", torch.version.cuda)
print("vllm", vllm.__version__)
print("flashinfer", flashinfer.__version__)
print("deep-gemm", metadata.version("deep-gemm"))
PY
  nvcc --version | grep -q 'release 13\.0' || die "nvcc is not CUDA 13.0"
  say "Setup complete in ${DSV4_HOME}"
}

pid_is_running() {
  [[ -f "$PID_FILE" ]] || return 1
  local pid
  pid="$(<"$PID_FILE")"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

port_is_open() {
  "${VENV}/bin/python" - "$VLLM_PORT" <<'PY'
import socket, sys
s = socket.socket()
s.settimeout(0.3)
try:
    raise SystemExit(0 if s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0 else 1)
finally:
    s.close()
PY
}

start_server() {
  preflight
  activate_runtime
  mkdir -p "$DSV4_HOME" "$HF_HOME" "$VLLM_CACHE_ROOT" "$FLASHINFER_WORKSPACE_BASE"
  if pid_is_running; then
    say "Already running with PID $(<"$PID_FILE")"
    return 0
  fi
  if port_is_open; then
    die "port ${VLLM_PORT} is already in use; set VLLM_PORT or stop the existing service"
  fi
  if [[ "$VLLM_HOST" != "127.0.0.1" && "$VLLM_HOST" != "localhost" ]]; then
    warn "VLLM_HOST=${VLLM_HOST} exposes the unauthenticated API beyond loopback; clients can then reach the model directly and bypass the LiteLLM gateway's keys and rate limits"
  fi

  say "Starting ${MODEL} with TP${TP_SIZE}/EP${TP_SIZE} on GPUs ${CUDA_VISIBLE_DEVICES}"
  nohup "${VENV}/bin/vllm" serve "$MODEL" \
    --host "$VLLM_HOST" \
    --port "$VLLM_PORT" \
    --trust-remote-code \
    --kv-cache-dtype fp8 \
    --block-size 256 \
    --enable-expert-parallel \
    --tensor-parallel-size "$TP_SIZE" \
    --gpu-memory-utilization "$GPU_MEMORY_UTILIZATION" \
    --max-model-len "$MAX_MODEL_LEN" \
    --max-num-seqs "$MAX_NUM_SEQS" \
    --max-num-batched-tokens "$MAX_NUM_BATCHED_TOKENS" \
    --enable-chunked-prefill \
    --enforce-eager \
    --tokenizer-mode deepseek_v4 \
    --tool-call-parser deepseek_v4 \
    --enable-auto-tool-choice \
    --reasoning-parser deepseek_v4 \
    >"$LOG_FILE" 2>&1 < /dev/null &
  local pid=$!
  printf '%s\n' "$pid" > "$PID_FILE"
  sleep 3
  if ! kill -0 "$pid" 2>/dev/null; then
    tail -n 100 "$LOG_FILE" >&2 || true
    die "vLLM exited during startup"
  fi
  say "Started PID ${pid}; first launch can take a long time"
  say "Follow logs: $0 logs"
}

stop_server() {
  if ! pid_is_running; then
    say "No running process recorded in ${PID_FILE}"
    return 0
  fi
  local pid cmdline
  pid="$(<"$PID_FILE")"
  cmdline="$(ps -p "$pid" -o args= 2>/dev/null || true)"
  [[ "$cmdline" == *vllm* && "$cmdline" == *DeepSeek-V4-Flash-0731* ]] \
    || die "PID ${pid} does not look like this DeepSeek vLLM service; refusing to stop it"
  say "Stopping PID ${pid}"
  kill "$pid"
  for _ in {1..60}; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  kill -0 "$pid" 2>/dev/null && die "PID ${pid} did not stop within 60 seconds"
  rm -f "$PID_FILE"
  say "Stopped"
}

status_server() {
  if pid_is_running; then
    local pid
    pid="$(<"$PID_FILE")"
    ps -p "$pid" -o pid,etime,stat,%cpu,%mem,args
    nvidia-smi --query-gpu=index,name,memory.used,memory.total,utilization.gpu --format=csv,noheader
    if port_is_open; then
      say "API is listening on ${VLLM_HOST}:${VLLM_PORT}"
    else
      say "Process is running but API is not ready yet"
    fi
  else
    say "Not running"
    return 0
  fi
}

test_api() {
  need curl
  say "Checking models endpoint"
  curl -fsS "http://127.0.0.1:${VLLM_PORT}/v1/models"
  printf '\n'
  say "Checking chat completion"
  curl -fsS "http://127.0.0.1:${VLLM_PORT}/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"${MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly OK.\"}],\"max_tokens\":64,\"temperature\":0}"
  printf '\n'
}

action="${1:-deploy}"
case "$action" in
  deploy) setup_stack; start_server ;;
  setup) setup_stack ;;
  start) start_server ;;
  stop) stop_server ;;
  restart) stop_server; start_server ;;
  status) status_server ;;
  logs) touch "$LOG_FILE"; exec tail -n 100 -F "$LOG_FILE" ;;
  test) test_api ;;
  *) die "unknown action '${action}'; use deploy|setup|start|stop|restart|status|logs|test" ;;
esac
