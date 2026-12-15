#!/usr/bin/env bash
# macOS: run open-skydive against the real local LLM (qwen4-35b-a3b on pgx) through an SSH tunnel.
# The API key is read from the macOS Keychain into the environment of this process only.
# Usage: scripts/run-local-llm.sh [--sim] "task..."
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FWD="127.0.0.1:30590:192.168.1.5:30590"

if ! pgrep -f "$FWD" >/dev/null; then
  echo "opening SSH tunnel to pgx ($FWD)"
  ssh -f -N -o ExitOnForwardFailure=yes -L "$FWD" pgx
fi

SKYDIVE_LLM_API_KEY="$(security find-generic-password -s "nas-setup · ai · qwen4-api-key" -a ai -w)"
export SKYDIVE_LLM_API_KEY
export SKYDIVE_LLM_BASE_URL="${SKYDIVE_LLM_BASE_URL:-http://127.0.0.1:30590/v1}"
export SKYDIVE_LLM_MODEL="${SKYDIVE_LLM_MODEL:-qwen4-35b-a3b}"
export SKYDIVE_REASONING_EFFORT="${SKYDIVE_REASONING_EFFORT:-low}"

(cd "$ROOT/core" && cargo build --workspace --quiet)
export SKYDIVE_AGENT_PATH="$ROOT/core/target/debug/skydive-agent"
ARGS=()
[[ "${1:-}" == "--sim" ]] && { ARGS+=(--sim); shift; }
cd "$ROOT/mac" && swift run --quiet skydive "${ARGS[@]}" --task "${1:?task required}"
# Close the tunnel when done: pkill -f "$FWD"
