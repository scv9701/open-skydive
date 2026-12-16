#!/usr/bin/env bash
# macOS: run open-skydive against your own OpenAI-compatible LLM server.
# The API key is read from the macOS Keychain into the environment of this process only.
# Optional SSH tunnel: set SKYDIVE_SSH_HOST and SKYDIVE_SSH_FORWARD (e.g. 127.0.0.1:30590:127.0.0.1:8000),
# or the app's SSHHost / SSHForward defaults. Nothing here points at a particular network.
# Usage: scripts/run-local-llm.sh [--sim] "task..."
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOMAIN="dev.falconeyes.openskydive"
setting() { # env var, defaults key
  local v="${!1:-}"
  [[ -n "$v" ]] || v="$(defaults read "$DOMAIN" "$2" 2>/dev/null || true)"
  printf '%s' "$v"
}

SSH_HOST="$(setting SKYDIVE_SSH_HOST SSHHost)"
FWD="$(setting SKYDIVE_SSH_FORWARD SSHForward)"
if [[ -n "$SSH_HOST" && -n "$FWD" ]]; then
  [[ "$SSH_HOST" =~ ^[A-Za-z0-9._@-]+$ && "$SSH_HOST" != -* ]] || { echo "bad SKYDIVE_SSH_HOST" >&2; exit 2; }
  [[ "$FWD" =~ ^(127\.0\.0\.1|localhost):[0-9]+:[A-Za-z0-9.-]+:[0-9]+$ ]] || { echo "SKYDIVE_SSH_FORWARD must be 127.0.0.1:PORT:HOST:PORT" >&2; exit 2; }
  if ! pgrep -f -- "$FWD" >/dev/null; then
    echo "opening SSH tunnel ($FWD via $SSH_HOST)"
    ssh -f -N -o ExitOnForwardFailure=yes -L "$FWD" -- "$SSH_HOST"
  fi
fi

if [[ -z "${SKYDIVE_LLM_API_KEY:-}" ]]; then
  SERVICE="$(setting SKYDIVE_KEYCHAIN_SERVICE KeychainService)"; SERVICE="${SERVICE:-open-skydive}"
  ACCOUNT="$(setting SKYDIVE_KEYCHAIN_ACCOUNT KeychainAccount)"; ACCOUNT="${ACCOUNT:-llm-api-key}"
  SKYDIVE_LLM_API_KEY="$(security find-generic-password -s "$SERVICE" -a "$ACCOUNT" -w)"
fi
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
