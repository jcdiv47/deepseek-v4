#!/usr/bin/env bash
set -Eeuo pipefail

# LiteLLM gateway in front of the DeepSeek V4 vLLM server, without Docker.
# Run this after dsv4-2pro6000.sh or dsv4-4pro6000.sh.
#
# A run of 'deploy' on a clean machine is expected to produce a working gateway
# with no manual follow-up: it installs uv, builds the venv from a lock file,
# generates the Prisma client, provisions PostgreSQL, starts the proxy, and then
# verifies a real completion end to end before reporting success.
#
# Usage:
#   ./litellm-server.sh deploy             # install LiteLLM + PostgreSQL, start, verify
#   ./litellm-server.sh setup              # install/update LiteLLM only
#   ./litellm-server.sh setup-db           # install/configure native PostgreSQL
#   ./litellm-server.sh start
#   ./litellm-server.sh stop
#   ./litellm-server.sh restart
#   ./litellm-server.sh status
#   ./litellm-server.sh logs
#   ./litellm-server.sh test
#   ./litellm-server.sh verify             # test, but non-zero exit on any failure
#   ./litellm-server.sh lock               # re-resolve and rewrite requirements.lock
#   ./litellm-server.sh generate-client    # force a Prisma client regeneration
#   ./litellm-server.sh rotate-master-key  # new master key, restart, verify
#   ./litellm-server.sh rotate-db-password # new PostgreSQL password, restart
#   ./litellm-server.sh create-key my-app  # requires PostgreSQL
#   ./litellm-server.sh show-master-key
#
# The salt key is deliberately not rotatable: it derives the encryption key for
# credentials stored in the database, so changing it makes existing encrypted
# values undecryptable. Back up salt.key and keep it.
#
# Useful overrides:
#   DSV4_HOME=/persistent/path/deepseek-v4
#   VLLM_API_BASE=http://127.0.0.1:8000/v1
#   VLLM_API_KEY=not-used
#   VLLM_MODEL=deepseek-ai/DeepSeek-V4-Flash-0731
#   LITELLM_HOST=0.0.0.0 LITELLM_PORT=4000
#   LITELLM_MODEL_NAME=deepseek-v4-flash
#   LITELLM_SKIP_DATABASE=1                 # master-key-only gateway
#   LITELLM_LOCK_FILE=/path/requirements.lock
#   LITELLM_REFRESH_LOCK=1                  # re-resolve instead of reusing the lock
#   NEW_MASTER_KEY=sk-...                   # rotate-master-key uses this instead of generating
#   KEY_RPM_LIMIT=60 KEY_TPM_LIMIT=500000 KEY_MAX_PARALLEL_REQUESTS=4

readonly DEFAULT_VLLM_MODEL="deepseek-ai/DeepSeek-V4-Flash-0731"
readonly DEFAULT_LITELLM_VERSION="1.97.0"
readonly DEFAULT_FASTAPI_VERSION="0.140.1"
readonly DEFAULT_PRISMA_VERSION="0.11.0"
readonly DB_NAME="litellm"
readonly DB_USER="litellm"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# A lock committed next to the script wins, so a fresh machine rebuilds the
# exact environment this one was verified against without any env vars.
REPO_LOCK_FILE="${SCRIPT_DIR}/litellm-requirements.lock"

DSV4_HOME="${DSV4_HOME:-$HOME/deepseek-v4}"
LITELLM_HOME="${LITELLM_HOME:-${DSV4_HOME}/litellm}"
VENV="${LITELLM_HOME}/.venv"
CONFIG_FILE="${LITELLM_CONFIG_FILE:-${LITELLM_HOME}/config.yaml}"
MASTER_KEY_FILE="${LITELLM_MASTER_KEY_FILE:-${LITELLM_HOME}/master.key}"
SALT_KEY_FILE="${LITELLM_SALT_KEY_FILE:-${LITELLM_HOME}/salt.key}"
DATABASE_URL_FILE="${LITELLM_DATABASE_URL_FILE:-${LITELLM_HOME}/database.url}"
LOG_FILE="${LITELLM_LOG_FILE:-${LITELLM_HOME}/litellm.log}"
PID_FILE="${LITELLM_PID_FILE:-${LITELLM_HOME}/litellm.pid}"
if [[ -n "${LITELLM_LOCK_FILE:-}" ]]; then
  LOCK_FILE="$LITELLM_LOCK_FILE"
elif [[ -s "$REPO_LOCK_FILE" || -w "$SCRIPT_DIR" ]]; then
  # Also used when the lock does not exist yet but the checkout is writable, so
  # the first resolve lands somewhere that can be committed and reused.
  LOCK_FILE="$REPO_LOCK_FILE"
else
  LOCK_FILE="${LITELLM_HOME}/requirements.lock"
fi
# Records the LiteLLM version the Prisma client was generated against, so an
# upgrade regenerates instead of running against a stale client.
CLIENT_STAMP_FILE="${LITELLM_CLIENT_STAMP_FILE:-${LITELLM_HOME}/.prisma-client.stamp}"
REFRESH_LOCK="${LITELLM_REFRESH_LOCK:-0}"

VLLM_API_BASE="${VLLM_API_BASE:-http://127.0.0.1:8000/v1}"
VLLM_API_KEY="${VLLM_API_KEY:-not-used}"
VLLM_MODEL="${VLLM_MODEL:-$DEFAULT_VLLM_MODEL}"
LITELLM_MODEL_NAME="${LITELLM_MODEL_NAME:-deepseek-v4-flash}"
LITELLM_VERSION="${LITELLM_VERSION:-$DEFAULT_LITELLM_VERSION}"
FASTAPI_VERSION="${LITELLM_FASTAPI_VERSION:-$DEFAULT_FASTAPI_VERSION}"
PRISMA_VERSION="${LITELLM_PRISMA_VERSION:-$DEFAULT_PRISMA_VERSION}"
LITELLM_HOST="${LITELLM_HOST:-0.0.0.0}"
LITELLM_PORT="${LITELLM_PORT:-4000}"
LITELLM_STARTUP_TIMEOUT="${LITELLM_STARTUP_TIMEOUT:-60}"
LITELLM_SKIP_DATABASE="${LITELLM_SKIP_DATABASE:-0}"

say() { printf '[litellm] %s\n' "$*"; }
warn() { printf '[litellm] WARNING: %s\n' "$*" >&2; }
die() { printf '[litellm] ERROR: %s\n' "$*" >&2; exit 1; }
trap 'die "command failed at line ${LINENO}"' ERR

need() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

is_true() {
  case "${1,,}" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

validate_settings() {
  [[ "$LITELLM_PORT" =~ ^[0-9]+$ ]] && (( LITELLM_PORT > 0 && LITELLM_PORT < 65536 )) \
    || die "LITELLM_PORT must be between 1 and 65535"
  [[ "$LITELLM_STARTUP_TIMEOUT" =~ ^[0-9]+$ ]] \
    || die "LITELLM_STARTUP_TIMEOUT must be a non-negative integer"
  [[ "$VLLM_MODEL" =~ ^[A-Za-z0-9._:/-]+$ ]] \
    || die "VLLM_MODEL contains unsupported characters"
  [[ "$LITELLM_MODEL_NAME" =~ ^[A-Za-z0-9._:/-]+$ ]] \
    || die "LITELLM_MODEL_NAME contains unsupported characters"
  [[ "$VLLM_API_BASE" == http://* || "$VLLM_API_BASE" == https://* ]] \
    || die "VLLM_API_BASE must begin with http:// or https://"
  VLLM_API_BASE="${VLLM_API_BASE%/}"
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
  [[ -x "${VENV}/bin/python" && -x "${VENV}/bin/litellm" ]] \
    || die "LiteLLM environment missing; run '$0 setup' first"
  export VIRTUAL_ENV="$VENV"
  export PATH="${VENV}/bin:$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
}

write_config() {
  umask 077
  cat >"$CONFIG_FILE" <<EOF
model_list:
  - model_name: "${LITELLM_MODEL_NAME}"
    litellm_params:
      model: "openai/${VLLM_MODEL}"
      api_base: "os.environ/VLLM_API_BASE"
      api_key: "os.environ/VLLM_API_KEY"
      timeout: 900
      stream_timeout: 900
      max_retries: 1
    model_info:
      mode: chat

general_settings:
  master_key: "os.environ/LITELLM_MASTER_KEY"

litellm_settings:
  set_verbose: false
EOF
  chmod 600 "$CONFIG_FILE"
}

ensure_master_key() {
  if [[ -n "${LITELLM_MASTER_KEY:-}" ]]; then
    [[ "$LITELLM_MASTER_KEY" == sk-* ]] || die "LITELLM_MASTER_KEY must start with sk-"
    if [[ ! -s "$MASTER_KEY_FILE" ]]; then
      umask 077
      printf '%s\n' "$LITELLM_MASTER_KEY" >"$MASTER_KEY_FILE"
      chmod 600 "$MASTER_KEY_FILE"
    fi
    return 0
  fi
  if [[ ! -s "$MASTER_KEY_FILE" ]]; then
    umask 077
    {
      printf 'sk-'
      "${VENV}/bin/python" -c 'import secrets; print(secrets.token_urlsafe(32))'
    } >"$MASTER_KEY_FILE"
    chmod 600 "$MASTER_KEY_FILE"
    say "Generated the LiteLLM master key in ${MASTER_KEY_FILE}"
  fi
  LITELLM_MASTER_KEY="$(<"$MASTER_KEY_FILE")"
  [[ "$LITELLM_MASTER_KEY" == sk-* ]] || die "the saved LiteLLM master key must start with sk-"
  export LITELLM_MASTER_KEY
}

ensure_salt_key() {
  if [[ -n "${LITELLM_SALT_KEY:-}" ]]; then
    if [[ ! -s "$SALT_KEY_FILE" ]]; then
      umask 077
      printf '%s\n' "$LITELLM_SALT_KEY" >"$SALT_KEY_FILE"
      chmod 600 "$SALT_KEY_FILE"
    fi
    return 0
  fi
  if [[ ! -s "$SALT_KEY_FILE" ]]; then
    umask 077
    {
      printf 'sk-'
      "${VENV}/bin/python" -c 'import secrets; print(secrets.token_urlsafe(32))'
    } >"$SALT_KEY_FILE"
    chmod 600 "$SALT_KEY_FILE"
    say "Generated the immutable LiteLLM salt key in ${SALT_KEY_FILE}"
  fi
  LITELLM_SALT_KEY="$(<"$SALT_KEY_FILE")"
  export LITELLM_SALT_KEY
}

load_database_url() {
  if [[ -z "${DATABASE_URL:-}" && -s "$DATABASE_URL_FILE" ]]; then
    DATABASE_URL="$(<"$DATABASE_URL_FILE")"
  fi
  if [[ -n "${DATABASE_URL:-}" ]]; then
    export DATABASE_URL
  fi
}

lock_matches_pins() {
  [[ -s "$LOCK_FILE" ]] || return 1
  grep -qixF "litellm==${LITELLM_VERSION}" "$LOCK_FILE" \
    && grep -qixF "fastapi==${FASTAPI_VERSION}" "$LOCK_FILE" \
    && grep -qixF "prisma==${PRISMA_VERSION}" "$LOCK_FILE"
}

write_lock() {
  local uv_bin="$1"
  "$uv_bin" pip freeze --python "${VENV}/bin/python" >"${LOCK_FILE}.tmp"
  mv "${LOCK_FILE}.tmp" "$LOCK_FILE"
  # Package pins hold no secrets, unlike the key and database files.
  chmod 644 "$LOCK_FILE"
  say "Wrote the resolved dependency set to ${LOCK_FILE}"
}

install_dependencies() {
  local uv_bin="$1"

  # Reusing the lock keeps every later machine byte-identical to the first one.
  # Without it, transitive dependencies float and a rebuild months from now can
  # pick up an incompatible LiteLLM dependency.
  if ! is_true "$REFRESH_LOCK" && lock_matches_pins; then
    say "Installing the locked dependency set from ${LOCK_FILE}"
    "$uv_bin" pip sync --python "${VENV}/bin/python" "$LOCK_FILE"
    return 0
  fi

  if [[ -s "$LOCK_FILE" ]] && ! lock_matches_pins; then
    say "${LOCK_FILE} does not match the requested pins; re-resolving"
  fi
  say "Resolving and installing LiteLLM proxy ${LITELLM_VERSION}"
  # LiteLLM 1.97.0 imports get_flat_dependant(), which FastAPI 0.141 removed.
  # Keep this pin until LiteLLM stops relying on that FastAPI internal API.
  "$uv_bin" pip install --python "${VENV}/bin/python" \
    "litellm[proxy]==${LITELLM_VERSION}" \
    "fastapi==${FASTAPI_VERSION}" \
    "prisma==${PRISMA_VERSION}"
  write_lock "$uv_bin"
}

prisma_schema_path() {
  "${VENV}/bin/python" -c 'import os, litellm.proxy
print(os.path.join(os.path.dirname(litellm.proxy.__file__), "schema.prisma"))'
}

# LiteLLM only reports "Unable to find Prisma binaries" at startup, and it
# decides that by importing Prisma itself, so probe the exact same way.
prisma_client_ready() {
  "${VENV}/bin/python" -c 'from prisma import Prisma' >/dev/null 2>&1
}

generate_prisma_client() {
  local schema
  schema="$(prisma_schema_path)"
  [[ -s "$schema" ]] || die "could not find LiteLLM's schema.prisma at ${schema}"
  say "Generating the Prisma client (this downloads the query engine once)"
  # 'pip install prisma' ships only the CLI; the client package and its engine
  # binaries do not exist until generate runs. The schema resolves its datasource
  # through env("DATABASE_URL"), which need not point at a live database here.
  DATABASE_URL="${DATABASE_URL:-postgresql://litellm:litellm@127.0.0.1:5432/litellm}" \
    "${VENV}/bin/prisma" generate --schema "$schema" >/dev/null \
    || die "prisma generate failed; rerun with '$0 generate-client' to see the output"
  prisma_client_ready \
    || die "prisma generate completed but 'from prisma import Prisma' still fails"
  umask 077
  printf '%s\n' "$LITELLM_VERSION" >"$CLIENT_STAMP_FILE"
  say "Prisma client generated for LiteLLM ${LITELLM_VERSION}"
}

ensure_prisma_client() {
  local stamp=""
  [[ -s "$CLIENT_STAMP_FILE" ]] && stamp="$(<"$CLIENT_STAMP_FILE")"
  if prisma_client_ready && [[ "$stamp" == "$LITELLM_VERSION" ]]; then
    return 0
  fi
  generate_prisma_client
}

setup_stack() {
  mkdir -p "$LITELLM_HOME"
  ensure_uv
  local uv_bin
  uv_bin="$(command -v uv)"

  say "Ensuring a separate Python 3.12 environment for LiteLLM"
  "$uv_bin" python install 3.12
  if [[ ! -x "${VENV}/bin/python" ]]; then
    "$uv_bin" venv --python 3.12 --seed "$VENV"
  fi
  "${VENV}/bin/python" -c 'import sys; assert sys.version_info[:2] == (3, 12)' \
    || die "${VENV} is not Python 3.12; move it aside and rerun setup"

  install_dependencies "$uv_bin"
  activate_runtime
  "${VENV}/bin/python" -c "import importlib.metadata as m
assert m.version('litellm') == '${LITELLM_VERSION}'
assert m.version('fastapi') == '${FASTAPI_VERSION}'
assert m.version('prisma') == '${PRISMA_VERSION}'
from fastapi.dependencies.utils import get_flat_dependant"

  ensure_prisma_client
  write_config
  ensure_master_key
  ensure_salt_key
  say "LiteLLM setup complete in ${LITELLM_HOME}"
}

as_root() {
  if (( EUID == 0 )); then
    "$@"
  else
    need sudo
    sudo "$@"
  fi
}

as_postgres() {
  if (( EUID == 0 )); then
    need runuser
    runuser -u postgres -- "$@"
  else
    need sudo
    sudo -u postgres "$@"
  fi
}

database_responds() {
  [[ -n "${DATABASE_URL:-}" ]] || return 1
  command -v psql >/dev/null 2>&1 || return 1
  psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -Atqc 'SELECT 1' 2>/dev/null | grep -qx 1
}

start_postgresql() {
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    say "Starting PostgreSQL with systemd"
    as_root systemctl enable --now postgresql
    return 0
  fi

  # Ubuntu's postgresql-common package provides cluster management that works
  # even when systemd is not PID 1 (containers, chroots, and managed servers).
  if command -v pg_lsclusters >/dev/null 2>&1 \
      && command -v pg_ctlcluster >/dev/null 2>&1; then
    local clusters
    clusters="$(pg_lsclusters --no-header 2>/dev/null || true)"
    if [[ -z "$clusters" ]]; then
      command -v pg_createcluster >/dev/null 2>&1 \
        || die "PostgreSQL is installed but pg_createcluster is unavailable"
      local pg_version
      pg_version="$(find /usr/lib/postgresql -mindepth 1 -maxdepth 1 -type d \
        -printf '%f\n' 2>/dev/null | sort -V | tail -n 1)"
      [[ -n "$pg_version" ]] || die "could not determine the installed PostgreSQL version"
      say "Creating PostgreSQL ${pg_version}/main without systemd"
      as_root pg_createcluster "$pg_version" main
      clusters="$(pg_lsclusters --no-header)"
    fi

    local version name port status owner data_directory log_file
    while read -r version name port status owner data_directory log_file; do
      [[ -n "$version" && -n "$name" ]] || continue
      if [[ "$status" != online* ]]; then
        say "Starting PostgreSQL cluster ${version}/${name} with pg_ctlcluster"
        as_root pg_ctlcluster "$version" "$name" start
      fi
    done <<<"$clusters"
    return 0
  fi

  if command -v service >/dev/null 2>&1; then
    say "Starting PostgreSQL with the service command"
    as_root service postgresql start
    return 0
  fi

  die "PostgreSQL is installed, but no supported service launcher was found (systemctl, pg_ctlcluster, or service)"
}

ensure_database_running() {
  [[ -n "${DATABASE_URL:-}" ]] || return 0
  database_responds && return 0
  if [[ "$DATABASE_URL" != *@127.0.0.1:* && "$DATABASE_URL" != *@localhost:* ]]; then
    die "the configured external DATABASE_URL is not reachable"
  fi
  start_postgresql
  local attempt
  for attempt in {1..30}; do
    database_responds && return 0
    sleep 1
  done
  die "PostgreSQL did not become ready within 30 seconds"
}

ensure_database_dependencies() {
  [[ -n "${DATABASE_URL:-}" ]] || return 0
  # Check the distribution metadata rather than importing: an ungenerated prisma
  # raises on plain 'import prisma', which would abort here for a condition that
  # ensure_prisma_client repairs on its own.
  "${VENV}/bin/python" -c 'import importlib.metadata as m; m.version("prisma")' >/dev/null 2>&1 \
    || die "LiteLLM database dependencies are missing; run '$0 setup' and try again"
  ensure_prisma_client
}

setup_database() {
  local supplied_database_url="${DATABASE_URL:-}"
  load_database_url
  if database_responds; then
    say "PostgreSQL is already configured"
    return 0
  fi
  if [[ -n "$supplied_database_url" ]]; then
    die "the supplied DATABASE_URL is not reachable; refusing to replace it with a local database"
  fi

  need apt-get
  say "Installing native PostgreSQL (sudo may prompt for your password)"
  as_root apt-get update
  as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y postgresql postgresql-client
  start_postgresql
  need psql

  local db_password
  db_password="$(${VENV}/bin/python -c 'import secrets; print(secrets.token_hex(32))')"
  say "Creating the local ${DB_NAME} database and ${DB_USER} role"
  as_postgres psql -v ON_ERROR_STOP=1 --set=litellm_password="$db_password" <<'SQL'
SELECT format('CREATE ROLE litellm LOGIN PASSWORD %L', :'litellm_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'litellm') \gexec
SELECT format('ALTER ROLE litellm WITH LOGIN PASSWORD %L', :'litellm_password') \gexec
SELECT 'CREATE DATABASE litellm OWNER litellm'
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'litellm') \gexec
ALTER DATABASE litellm OWNER TO litellm;
SQL

  DATABASE_URL="postgresql://${DB_USER}:${db_password}@127.0.0.1:5432/${DB_NAME}"
  export DATABASE_URL
  umask 077
  printf '%s\n' "$DATABASE_URL" >"$DATABASE_URL_FILE"
  chmod 600 "$DATABASE_URL_FILE"
  database_responds || die "PostgreSQL was configured but the LiteLLM connection test failed"
  say "PostgreSQL is ready; its connection URL is stored in ${DATABASE_URL_FILE}"
}

pid_is_running() {
  [[ -f "$PID_FILE" ]] || return 1
  local pid
  pid="$(<"$PID_FILE")"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

port_is_open() {
  local port="$1"
  "${VENV}/bin/python" - "$port" <<'PY'
import socket
import sys

with socket.socket() as sock:
    sock.settimeout(0.3)
    raise SystemExit(0 if sock.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0 else 1)
PY
}

vllm_is_ready() {
  curl -fsS --max-time 3 "${VLLM_API_BASE}/models" \
    -H "Authorization: Bearer ${VLLM_API_KEY}" >/dev/null 2>&1
}

litellm_is_ready() {
  curl -fsS --max-time 3 "http://127.0.0.1:${LITELLM_PORT}/health/liveliness" \
    >/dev/null 2>&1
}

# Reads /proc directly instead of shelling out to ss, which is absent from
# slim container images; the earlier ss-based check silently passed there and
# never reported a publicly bound vLLM.
listens_on_all_interfaces() {
  local port="$1"
  "${VENV}/bin/python" - "$port" <<'PY'
import sys

LISTEN = "0A"
WILDCARD = {"00000000", "0" * 32}
want = int(sys.argv[1])
checked = False

for path in ("/proc/net/tcp", "/proc/net/tcp6"):
    try:
        with open(path) as handle:
            rows = handle.read().splitlines()[1:]
    except OSError:
        continue
    checked = True
    for row in rows:
        fields = row.split()
        if len(fields) < 4 or fields[3] != LISTEN:
            continue
        local_address, _, local_port = fields[1].rpartition(":")
        if int(local_port, 16) == want and local_address in WILDCARD:
            raise SystemExit(0)

raise SystemExit(1 if checked else 2)
PY
}

warn_if_vllm_is_public() {
  local vllm_port="${VLLM_API_BASE##*:}"
  vllm_port="${vllm_port%%/*}"
  [[ "$vllm_port" =~ ^[0-9]+$ ]] || return 0
  local result=0
  listens_on_all_interfaces "$vllm_port" || result=$?
  case "$result" in
    0) warn "vLLM listens on every interface on port ${vllm_port}; clients can reach the model directly and bypass LiteLLM's keys and rate limits. Restart vLLM with --host 127.0.0.1, or firewall that port" ;;
    2) warn "could not read /proc/net/tcp; skipped the check for a publicly bound vLLM on port ${vllm_port}" ;;
  esac
}

start_server() {
  need curl
  validate_settings
  activate_runtime
  ensure_master_key
  ensure_salt_key
  load_database_url
  ensure_database_dependencies
  ensure_database_running
  write_config
  mkdir -p "$LITELLM_HOME"

  if pid_is_running; then
    say "Already running with PID $(<"$PID_FILE")"
    return 0
  fi
  rm -f "$PID_FILE"
  if port_is_open "$LITELLM_PORT"; then
    die "port ${LITELLM_PORT} is already in use; set LITELLM_PORT or stop the existing service"
  fi
  if [[ -z "${DATABASE_URL:-}" ]]; then
    warn "DATABASE_URL is not configured; virtual keys, spend tracking, and persistent UI management will be unavailable"
    warn "run '$0 setup-db' and restart to enable them"
  fi
  if ! vllm_is_ready; then
    warn "vLLM is not ready at ${VLLM_API_BASE}; LiteLLM will start, but requests will fail until vLLM finishes loading"
  fi
  warn_if_vllm_is_public
  if [[ "$LITELLM_HOST" == "0.0.0.0" ]]; then
    warn "LiteLLM will listen on every interface; place port ${LITELLM_PORT} behind TLS and a firewall"
  fi

  export VLLM_API_BASE VLLM_API_KEY LITELLM_MASTER_KEY LITELLM_SALT_KEY
  say "Starting LiteLLM ${LITELLM_VERSION} on ${LITELLM_HOST}:${LITELLM_PORT}"
  nohup "${VENV}/bin/litellm" \
    --config "$CONFIG_FILE" \
    --host "$LITELLM_HOST" \
    --port "$LITELLM_PORT" \
    >"$LOG_FILE" 2>&1 < /dev/null &
  local pid=$!
  printf '%s\n' "$pid" >"$PID_FILE"

  local waited=0
  while (( waited < LITELLM_STARTUP_TIMEOUT )); do
    if ! kill -0 "$pid" 2>/dev/null; then
      tail -n 100 "$LOG_FILE" >&2 || true
      rm -f "$PID_FILE"
      die "LiteLLM exited during startup"
    fi
    if litellm_is_ready; then
      say "Started PID ${pid}"
      say "Client endpoint: http://SERVER_IP:${LITELLM_PORT}/v1"
      say "Admin UI: http://SERVER_IP:${LITELLM_PORT}/ui"
      say "Follow logs: $0 logs"
      return 0
    fi
    sleep 1
    ((waited += 1))
  done
  warn "PID ${pid} is running but the health endpoint was not ready after ${LITELLM_STARTUP_TIMEOUT}s"
  warn "inspect the log with '$0 logs'"
}

stop_server() {
  if ! pid_is_running; then
    rm -f "$PID_FILE"
    say "No running LiteLLM process recorded"
    return 0
  fi
  local pid cmdline
  pid="$(<"$PID_FILE")"
  cmdline="$(ps -p "$pid" -o args= 2>/dev/null || true)"
  [[ "$cmdline" == *litellm* && "$cmdline" == *"$CONFIG_FILE"* ]] \
    || die "PID ${pid} does not look like this LiteLLM service; refusing to stop it"
  say "Stopping PID ${pid}"
  kill "$pid"
  for _ in {1..30}; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  kill -0 "$pid" 2>/dev/null && die "PID ${pid} did not stop within 30 seconds"
  rm -f "$PID_FILE"
  say "Stopped"
}

status_server() {
  activate_runtime
  load_database_url
  if pid_is_running; then
    local pid
    pid="$(<"$PID_FILE")"
    ps -p "$pid" -o pid,etime,stat,%cpu,%mem,args
    if litellm_is_ready; then
      say "LiteLLM is ready on ${LITELLM_HOST}:${LITELLM_PORT}"
    else
      warn "LiteLLM process is running but its health endpoint is not ready"
    fi
  else
    say "LiteLLM is not running"
  fi
  if vllm_is_ready; then
    say "vLLM backend is ready at ${VLLM_API_BASE}"
  else
    warn "vLLM backend is not ready at ${VLLM_API_BASE}"
  fi
  if database_responds; then
    say "PostgreSQL is ready"
  else
    warn "PostgreSQL is not configured or not reachable"
  fi
  if prisma_client_ready; then
    say "Prisma client is generated"
  else
    warn "Prisma client is not generated; run '$0 generate-client'"
  fi
}

test_api() {
  need curl
  activate_runtime
  ensure_master_key
  say "Checking LiteLLM health"
  curl -fsS "http://127.0.0.1:${LITELLM_PORT}/health/liveliness"
  printf '\n'
  say "Checking the model list"
  curl -fsS "http://127.0.0.1:${LITELLM_PORT}/v1/models" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}"
  printf '\n'
  say "Checking a DeepSeek V4 chat completion through LiteLLM"
  curl -fsS "http://127.0.0.1:${LITELLM_PORT}/v1/chat/completions" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"${LITELLM_MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly OK.\"}],\"max_tokens\":64,\"temperature\":1.0,\"top_p\":0.95}"
  printf '\n'
}

# 'test' prints whatever the proxy returns; 'verify' asserts on it so an
# automated deploy fails loudly instead of looking green with a broken backend.
verify_deployment() {
  need curl
  activate_runtime
  ensure_master_key
  load_database_url

  local waited=0
  until litellm_is_ready; do
    (( waited < LITELLM_STARTUP_TIMEOUT )) \
      || die "LiteLLM was not ready after ${LITELLM_STARTUP_TIMEOUT}s"
    sleep 1
    ((waited += 1))
  done
  say "LiteLLM is live"

  local models
  models="$(curl -fsS "http://127.0.0.1:${LITELLM_PORT}/v1/models" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}")" \
    || die "the model list request failed"
  # The payloads travel in the environment because the heredoc owns stdin.
  MODEL_NAME="$LITELLM_MODEL_NAME" MODELS_JSON="$models" "${VENV}/bin/python" - <<'PY' \
    || die "'${LITELLM_MODEL_NAME}' is missing from the model list"
import json, os, sys
served = {entry["id"] for entry in json.loads(os.environ["MODELS_JSON"])["data"]}
sys.exit(0 if os.environ["MODEL_NAME"] in served else 1)
PY
  say "Model ${LITELLM_MODEL_NAME} is served"

  local completion
  completion="$(curl -fsS "http://127.0.0.1:${LITELLM_PORT}/v1/chat/completions" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"${LITELLM_MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly OK.\"}],\"max_tokens\":64,\"temperature\":1.0,\"top_p\":0.95}")" \
    || die "the chat completion request failed; check '$0 logs'"
  COMPLETION_JSON="$completion" "${VENV}/bin/python" - <<'PY' \
    || die "the chat completion returned no usable content"
import json, os
payload = json.loads(os.environ["COMPLETION_JSON"])
content = payload["choices"][0]["message"]["content"]
assert content and content.strip(), "empty completion content"
print(f"[litellm] Completion returned {content.strip()!r} from {payload.get('model')}")
PY

  if [[ -n "${DATABASE_URL:-}" ]]; then
    database_responds || die "DATABASE_URL is configured but PostgreSQL is not reachable"
    say "PostgreSQL is reachable; virtual keys and spend tracking are available"
  else
    warn "no DATABASE_URL; running master-key-only without virtual keys or spend tracking"
  fi
  say "Verification passed"
}

create_key() {
  local application="${1:-client}"
  [[ "$application" =~ ^[A-Za-z0-9._-]+$ ]] \
    || die "application name may contain only letters, numbers, dot, underscore, and hyphen"
  need curl
  activate_runtime
  ensure_master_key
  load_database_url
  database_responds || die "PostgreSQL is required; run '$0 setup-db' first"

  local duration="${KEY_DURATION:-30d}"
  local rpm="${KEY_RPM_LIMIT:-60}"
  local tpm="${KEY_TPM_LIMIT:-500000}"
  local parallel="${KEY_MAX_PARALLEL_REQUESTS:-4}"
  [[ "$rpm" =~ ^[0-9]+$ && "$tpm" =~ ^[0-9]+$ && "$parallel" =~ ^[0-9]+$ ]] \
    || die "key rate limits must be non-negative integers"

  local payload
  payload="$(APPLICATION="$application" MODEL_NAME="$LITELLM_MODEL_NAME" DURATION="$duration" \
    RPM="$rpm" TPM="$tpm" PARALLEL="$parallel" "${VENV}/bin/python" - <<'PY'
import json
import os

print(json.dumps({
    "models": [os.environ["MODEL_NAME"]],
    "duration": os.environ["DURATION"],
    "rpm_limit": int(os.environ["RPM"]),
    "tpm_limit": int(os.environ["TPM"]),
    "max_parallel_requests": int(os.environ["PARALLEL"]),
    "metadata": {"application": os.environ["APPLICATION"]},
}))
PY
)"
  curl -fsS "http://127.0.0.1:${LITELLM_PORT}/key/generate" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
    -H 'Content-Type: application/json' \
    --data "$payload"
  printf '\n'
}

# Rotations restart only a gateway that was already up, so running one against a
# stopped service does not start it as a side effect.
restart_if_running() {
  if pid_is_running; then
    say "Restarting to pick up the new credential"
    stop_server
    start_server
    verify_deployment
  else
    say "LiteLLM is not running; the new credential applies at the next start"
  fi
}

backup_file() {
  local path="$1"
  [[ -s "$path" ]] || return 0
  cp -p "$path" "${path}.bak"
  chmod 600 "${path}.bak"
  say "Saved the previous value to ${path}.bak"
}

rotate_master_key() {
  activate_runtime
  # ensure_master_key prefers an exported key over the file, which would make the
  # rotation look successful while the old file value is what actually loads.
  if [[ -n "${LITELLM_MASTER_KEY:-}" ]]; then
    say "Ignoring the LITELLM_MASTER_KEY already in the environment; the file is the source of truth"
    unset LITELLM_MASTER_KEY
  fi

  local new_key="${NEW_MASTER_KEY:-}"
  if [[ -n "$new_key" ]]; then
    [[ "$new_key" == sk-* ]] || die "NEW_MASTER_KEY must start with sk-"
  else
    new_key="sk-$("${VENV}/bin/python" -c 'import secrets; print(secrets.token_urlsafe(32))')"
  fi

  backup_file "$MASTER_KEY_FILE"
  umask 077
  printf '%s\n' "$new_key" >"${MASTER_KEY_FILE}.tmp"
  mv "${MASTER_KEY_FILE}.tmp" "$MASTER_KEY_FILE"
  chmod 600 "$MASTER_KEY_FILE"
  say "Rotated the master key in ${MASTER_KEY_FILE}"
  # Virtual keys are stored as hashes and are unaffected by this rotation.
  say "Existing virtual keys keep working; only the master key changed"

  restart_if_running
  printf '%s\n' "$new_key"
}

rotate_db_password() {
  activate_runtime
  load_database_url
  [[ -n "${DATABASE_URL:-}" ]] \
    || die "no DATABASE_URL is configured; run '$0 setup-db' first"
  [[ "$DATABASE_URL" == *@127.0.0.1:* || "$DATABASE_URL" == *@localhost:* ]] \
    || die "DATABASE_URL points at an external database; rotate its password there and update ${DATABASE_URL_FILE}"
  [[ "$DATABASE_URL" == *"://${DB_USER}:"* && "$DATABASE_URL" == *"/${DB_NAME}" ]] \
    || die "DATABASE_URL does not use the ${DB_USER}/${DB_NAME} role this script manages; rotate it manually"
  ensure_database_running
  database_responds || die "PostgreSQL is not reachable; refusing to rotate a password it cannot apply"

  local new_password
  new_password="$("${VENV}/bin/python" -c 'import secrets; print(secrets.token_hex(32))')"
  say "Setting a new password for the ${DB_USER} role"
  as_postgres psql -v ON_ERROR_STOP=1 --set=litellm_password="$new_password" <<'SQL'
SELECT format('ALTER ROLE litellm WITH LOGIN PASSWORD %L', :'litellm_password') \gexec
SQL

  backup_file "$DATABASE_URL_FILE"
  local previous_url="$DATABASE_URL"
  DATABASE_URL="postgresql://${DB_USER}:${new_password}@127.0.0.1:5432/${DB_NAME}"
  export DATABASE_URL
  if ! database_responds; then
    # The role already has the new password, so the old URL is dead either way;
    # say so plainly rather than leaving a half-applied rotation unexplained.
    warn "the new credential did not authenticate; the previous URL is in ${DATABASE_URL_FILE}.bak but its password no longer exists"
    DATABASE_URL="$previous_url"
    die "database password rotation failed"
  fi
  umask 077
  printf '%s\n' "$DATABASE_URL" >"${DATABASE_URL_FILE}.tmp"
  mv "${DATABASE_URL_FILE}.tmp" "$DATABASE_URL_FILE"
  chmod 600 "$DATABASE_URL_FILE"
  say "Rotated the database password and updated ${DATABASE_URL_FILE}"

  restart_if_running
}

show_master_key() {
  activate_runtime
  ensure_master_key
  printf '%s\n' "$LITELLM_MASTER_KEY"
}

validate_settings
action="${1:-deploy}"
case "$action" in
  deploy)
    setup_stack
    if ! is_true "$LITELLM_SKIP_DATABASE"; then
      setup_database
    fi
    start_server
    verify_deployment
    ;;
  setup) setup_stack ;;
  setup-db)
    activate_runtime
    setup_database
    ;;
  lock)
    REFRESH_LOCK=1
    setup_stack
    ;;
  generate-client)
    activate_runtime
    load_database_url
    generate_prisma_client
    ;;
  verify) verify_deployment ;;
  rotate-master-key) rotate_master_key ;;
  rotate-db-password) rotate_db_password ;;
  start) start_server ;;
  stop) stop_server ;;
  restart) stop_server; start_server ;;
  status) status_server ;;
  logs) mkdir -p "$LITELLM_HOME"; touch "$LOG_FILE"; exec tail -n 100 -F "$LOG_FILE" ;;
  test) test_api ;;
  create-key) create_key "${2:-client}" ;;
  show-master-key) show_master_key ;;
  *)
    die "unknown action '${action}'; use deploy|setup|setup-db|lock|generate-client|start|stop|restart|status|logs|test|verify|rotate-master-key|rotate-db-password|create-key|show-master-key"
    ;;
esac
