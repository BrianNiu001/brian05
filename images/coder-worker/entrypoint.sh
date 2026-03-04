#!/usr/bin/env bash
set -euo pipefail

# Start opencode serve in background if configured
if [ -n "${OPENCODE_SERVE:-}" ]; then
  echo "[coder-worker] Starting opencode serve on port ${OPENCODE_PORT:-4096}..."
  opencode serve \
    --port "${OPENCODE_PORT:-4096}" \
    --hostname 0.0.0.0 &
  OPENCODE_PID=$!

  # Wait for opencode to be ready
  for i in $(seq 1 30); do
    if curl -sf "http://localhost:${OPENCODE_PORT:-4096}/health" >/dev/null 2>&1; then
      echo "[coder-worker] opencode ready."
      break
    fi
    sleep 1
  done
fi

# Execute the original openclaw entrypoint
exec /usr/local/bin/openclaw "$@"
