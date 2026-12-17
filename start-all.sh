#!/bin/bash
set -euo pipefail

EXPLORER_PID=""
WRAPPER_PID=""
LC0_WRAPPER_PID=""
CADDY_PID=""

EXPLORER_READY_TIMEOUT_SECONDS=120
WRAPPER_READY_TIMEOUT_SECONDS=30
LC0_READY_TIMEOUT_SECONDS=120
PROCESS_RESTART_LIMIT=5
PROCESS_RESTART_DELAY_SECONDS=2
SUPERVISE_POLL_SECONDS=2
# RocksDB memory limits. The service has 512 MiB in total and one Stockfish session takes about 250,
# so the explorer cannot run on its own defaults (4 GiB cache, 128 MiB write buffers).
EXPLORER_DB_CACHE_BYTES=$((32 * 1024 * 1024))
EXPLORER_DB_WRITE_BUFFER_BYTES=$((16 * 1024 * 1024))

cleanup() {
  if [[ -n "${CADDY_PID}" ]]; then
    kill "${CADDY_PID}" 2>/dev/null || true
    wait "${CADDY_PID}" 2>/dev/null || true
  fi
  if [[ -n "${LC0_WRAPPER_PID}" ]]; then
    kill "${LC0_WRAPPER_PID}" 2>/dev/null || true
    wait "${LC0_WRAPPER_PID}" 2>/dev/null || true
  fi
  if [[ -n "${WRAPPER_PID}" ]]; then
    kill "${WRAPPER_PID}" 2>/dev/null || true
    wait "${WRAPPER_PID}" 2>/dev/null || true
  fi
  if [[ -n "${EXPLORER_PID}" ]]; then
    kill "${EXPLORER_PID}" 2>/dev/null || true
    wait "${EXPLORER_PID}" 2>/dev/null || true
  fi
}

trap 'cleanup; exit 0' TERM INT

process_is_alive() {
  local pid="$1"
  if [[ -z "${pid}" ]]; then
    return 1
  fi
  kill -0 "${pid}" 2>/dev/null
}

wait_for_http() {
  local url="$1"
  local timeout_seconds="$2"
  local pid="$3"
  local label="$4"
  echo "=== Waiting for ${label} (${url}) ==="
  local i
  for i in $(seq 1 "${timeout_seconds}"); do
    if curl -sf "${url}" >/dev/null 2>&1; then
      echo "→ ${label} is up."
      return 0
    fi
    if ! process_is_alive "${pid}"; then
      echo "ERROR: ${label} process exited before becoming ready (pid=${pid})" >&2
      return 1
    fi
    sleep 1
  done
  echo "ERROR: ${label} did not become ready at ${url}" >&2
  return 1
}

start_explorer() {
  echo "=== Starting lila-openingexplorer on 127.0.0.1:9002 ==="
  DISABLE_BLACKLIST_UPDATE="${DISABLE_BLACKLIST_UPDATE:-1}" \
    /usr/local/bin/lila-openingexplorer --db /data/_db --bind 127.0.0.1:9002 \
    --db-cache "${EXPLORER_DB_CACHE_BYTES}" \
    --db-write-buffer "${EXPLORER_DB_WRITE_BUFFER_BYTES}" &
  EXPLORER_PID="${!}"
}

start_stockfish_wrapper() {
  echo "=== Starting Stockfish HTTP wrapper on 127.0.0.1:8082 ==="
  /usr/local/bin/stockfish-http-wrapper --port 8082 --binary /usr/local/bin/stockfish &
  WRAPPER_PID="${!}"
}

start_lc0_wrapper() {
  echo "=== Starting lc0 HTTP wrapper on 127.0.0.1:8083 ==="
  /usr/local/bin/lc0-http-wrapper \
    --port 8083 \
    --binary /usr/local/bin/lc0 \
    --weights /usr/local/share/lc0/weights.pb.gz &
  LC0_WRAPPER_PID="${!}"
}

restart_named_process() {
  local name="$1"
  local attempt="$2"
  echo "WARNING: ${name} process died; restart attempt ${attempt}/${PROCESS_RESTART_LIMIT}" >&2
  sleep "${PROCESS_RESTART_DELAY_SECONDS}"
  case "${name}" in
    explorer)
      start_explorer
      wait_for_http "http://127.0.0.1:9002/monitor" "${EXPLORER_READY_TIMEOUT_SECONDS}" "${EXPLORER_PID}" "Explorer"
      ;;
    stockfish-wrapper)
      start_stockfish_wrapper
      wait_for_http "http://127.0.0.1:8082/stockfish/ready" "${WRAPPER_READY_TIMEOUT_SECONDS}" "${WRAPPER_PID}" "Stockfish wrapper"
      ;;
    lc0-wrapper)
      start_lc0_wrapper
      wait_for_http "http://127.0.0.1:8083/lc0/health" "${LC0_READY_TIMEOUT_SECONDS}" "${LC0_WRAPPER_PID}" "lc0 wrapper"
      ;;
    *)
      echo "ERROR: unknown process name ${name}" >&2
      return 1
      ;;
  esac
}

# Masters database swap and rollback, applied before the explorer opens /data/_db.
# A new database is staged by /usr/local/bin/masters-db-stage (/data/_db.next plus the
# /data/_db.next.ready marker); a rollback is requested by /usr/local/bin/masters-db-rollback
# (/data/_db.rollback). Both take effect here, while nothing holds the RocksDB lock.
apply_pending_db_change() {
  local data_dir="/data"
  if [[ -f "${data_dir}/_db.rollback" ]]; then
    if [[ ! -f "${data_dir}/_db.prev/CURRENT" ]]; then
      echo "ERROR: rollback requested but ${data_dir}/_db.prev has no database" >&2
      return 1
    fi
    local failed="${data_dir}/_db.failed.$(date -u +%Y%m%dT%H%M%SZ)"
    echo "=== Rolling back masters database: ${data_dir}/_db -> ${failed}, ${data_dir}/_db.prev -> ${data_dir}/_db ==="
    mv "${data_dir}/_db" "${failed}"
    mv "${data_dir}/_db.prev" "${data_dir}/_db"
    rm -f "${data_dir}/_db.rollback"
    sync
    return 0
  fi
  if [[ -f "${data_dir}/_db.next.ready" ]]; then
    if [[ ! -f "${data_dir}/_db.next/CURRENT" ]]; then
      echo "ERROR: swap requested but ${data_dir}/_db.next has no database" >&2
      return 1
    fi
    echo "=== Swapping masters database: ${data_dir}/_db -> ${data_dir}/_db.prev, ${data_dir}/_db.next -> ${data_dir}/_db ==="
    rm -rf "${data_dir}/_db.prev"
    mv "${data_dir}/_db" "${data_dir}/_db.prev"
    mv "${data_dir}/_db.next" "${data_dir}/_db"
    rm -f "${data_dir}/_db.next.ready"
    sync
  fi
}

if ! apply_pending_db_change; then
  exit 1
fi

start_explorer
if ! wait_for_http "http://127.0.0.1:9002/monitor" "${EXPLORER_READY_TIMEOUT_SECONDS}" "${EXPLORER_PID}" "Explorer"; then
  cleanup
  exit 1
fi

start_stockfish_wrapper
if ! wait_for_http "http://127.0.0.1:8082/stockfish/ready" "${WRAPPER_READY_TIMEOUT_SECONDS}" "${WRAPPER_PID}" "Stockfish wrapper"; then
  cleanup
  exit 1
fi

start_lc0_wrapper

PORT_VALUE="${PORT:-8080}"
echo "=== Starting Caddy on port ${PORT_VALUE} ==="
/usr/local/bin/caddy run --config /etc/Caddyfile --adapter caddyfile &
CADDY_PID="${!}"

explorer_restarts=0
wrapper_restarts=0
lc0_restarts=0
while true; do
  if ! process_is_alive "${CADDY_PID}"; then
    echo "ERROR: Caddy exited" >&2
    cleanup
    exit 1
  fi
  if ! process_is_alive "${EXPLORER_PID}"; then
    wait "${EXPLORER_PID}" || true
    explorer_restarts=$((explorer_restarts + 1))
    if [[ "${explorer_restarts}" -gt "${PROCESS_RESTART_LIMIT}" ]]; then
      echo "ERROR: Explorer exceeded restart limit ${PROCESS_RESTART_LIMIT}" >&2
      cleanup
      exit 1
    fi
    if ! restart_named_process "explorer" "${explorer_restarts}"; then
      cleanup
      exit 1
    fi
    continue
  fi
  if ! process_is_alive "${WRAPPER_PID}"; then
    wait "${WRAPPER_PID}" || true
    wrapper_restarts=$((wrapper_restarts + 1))
    if [[ "${wrapper_restarts}" -gt "${PROCESS_RESTART_LIMIT}" ]]; then
      echo "ERROR: Stockfish wrapper exceeded restart limit ${PROCESS_RESTART_LIMIT}" >&2
      cleanup
      exit 1
    fi
    if ! restart_named_process "stockfish-wrapper" "${wrapper_restarts}"; then
      cleanup
      exit 1
    fi
    continue
  fi
  if ! process_is_alive "${LC0_WRAPPER_PID}"; then
    wait "${LC0_WRAPPER_PID}" || true
    lc0_restarts=$((lc0_restarts + 1))
    if [[ "${lc0_restarts}" -gt "${PROCESS_RESTART_LIMIT}" ]]; then
      echo "ERROR: lc0 wrapper exceeded restart limit ${PROCESS_RESTART_LIMIT}" >&2
      cleanup
      exit 1
    fi
    if ! restart_named_process "lc0-wrapper" "${lc0_restarts}"; then
      cleanup
      exit 1
    fi
    continue
  fi
  sleep "${SUPERVISE_POLL_SECONDS}"
done
