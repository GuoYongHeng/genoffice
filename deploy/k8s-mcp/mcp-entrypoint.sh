#!/usr/bin/env bash
set -euo pipefail

PORT="${GENOFFICE_MCP_PORT:-3000}"
HOST="${GENOFFICE_MCP_HOST:-0.0.0.0}"

# 启动常驻虚拟显示，供按需拉起的 Electron --headless-export 使用
if [ "${GENOFFICE_XVFB:-1}" = "1" ] && [ -z "${DISPLAY:-}" ]; then
  Xvfb :99 -screen 0 1920x1080x24 -nolisten tcp >/dev/null 2>&1 &
  XVFB_PID=$!
  export DISPLAY=:99
  for _ in $(seq 1 50); do
    [ -S /tmp/.X11-unix/X99 ] && break
    sleep 0.1
  done
  if [ ! -S /tmp/.X11-unix/X99 ]; then
    echo "mcp-entrypoint: Xvfb failed to start on :99" >&2
    exit 1
  fi
  trap 'kill "$XVFB_PID" 2>/dev/null || true' EXIT INT TERM
fi

EXTRA_ARGS=()
if [ "${GENOFFICE_MCP_COMPACT_SCHEMAS:-0}" = "1" ]; then
  EXTRA_ARGS+=(--compact-schemas)
fi

exec /opt/GenOffice/resources/cli/genoffice mcp \
  --http "$PORT" \
  --host "$HOST" \
  "${EXTRA_ARGS[@]}"
