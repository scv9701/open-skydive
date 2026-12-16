#!/usr/bin/env bash
# End-to-end: Swift host (skydive CLI, simulated desktop) <-> Rust core <-> mock LLM.
# No network, no real LLM, no API key needed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-38590}"
TASK="${1:-메모에 '안녕 Skydive' 라고 쓰고 저장해줘}"

(cd "$ROOT/core" && cargo build --workspace --quiet)
export MOCK_LLM_API_KEY="e2e-dummy-key"
"$ROOT/core/target/debug/mock-llm" --host 127.0.0.1 --port "$PORT" 2>"$(mktemp -t open-skydive-mock)" &
MOCK_PID=$!
trap 'kill $MOCK_PID 2>/dev/null || true' EXIT
for _ in $(seq 50); do curl -fs -H "Authorization: Bearer $MOCK_LLM_API_KEY" "http://127.0.0.1:$PORT/v1/models" >/dev/null && break; sleep 0.1; done

export SKYDIVE_LLM_BASE_URL="http://127.0.0.1:$PORT/v1"
export SKYDIVE_LLM_API_KEY="$MOCK_LLM_API_KEY"
export SKYDIVE_AGENT_PATH="$ROOT/core/target/debug/skydive-agent"

if command -v swift >/dev/null; then
  echo "== Swift host -> Rust core -> mock LLM (${SKYDIVE_LLM_API:-openai}) =="
  (cd "$ROOT/mac" && swift run --quiet skydive --sim --yes --task "$TASK")
  if [[ $# -eq 0 ]]; then
    echo "== multi-turn: compound command + follow-up on one agent process =="
    (cd "$ROOT/mac" && swift run --quiet skydive --sim --yes \
      --task "README 열고 뒤로 가서 mac 폴더 열어줘" --task "뒤로 가서 docs 폴더 열어줘")
  fi
else
  echo "swift not found; running the Rust-only sim (scripts/install-swift-linux.sh installs Swift on Linux)"
  "$SKYDIVE_AGENT_PATH" --sim --task "$TASK"
fi

if [[ $# -eq 0 ]] && command -v swift >/dev/null; then
  echo "== live mode (v0.3): Swift LiveSession <-> Rust core <-> mock LLM =="
  (cd "$ROOT/mac" && swift test --filter LiveIntegrationTests 2>&1 | grep -E "error|passed|failed" | tail -3)
fi

if [[ $# -eq 0 ]]; then
  echo "== live mode (v0.3): three utterances into one persistent session, user grabs the mouse in the first =="
  "$SKYDIVE_AGENT_PATH" --sim --live --takeover-after 2 \
    --task "README 열고 뒤로 가서 mac 폴더 열어줘" --task "뒤로 가서 docs 폴더 열어줘" \
    --task "메모에 '다 했다' 라고 쓰고 저장해줘" >/dev/null || true
  "$SKYDIVE_AGENT_PATH" --sim --live \
    --task "README 열고 뒤로 가서 mac 폴더 열어줘" --task "뒤로 가서 docs 폴더 열어줘" \
    --task "메모에 '다 했다' 라고 쓰고 저장해줘" >/dev/null
fi
