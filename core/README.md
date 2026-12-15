# open-skydive core (Rust)

The agent core of open-skydive. The contract with the Swift host is
[`../docs/PROTOCOL.md`](../docs/PROTOCOL.md) (NDJSON over stdio).

| crate | what |
|---|---|
| `crates/skydive-core` | protocol types, env config, streaming LLM client (OpenAI `/chat/completions`, Anthropic `/messages`), incremental action parser, safety gate, pipelined agent loop (generic over `Io`), simulated Notes desktop, stdio `Io` |
| `crates/skydive-agent` | bin `skydive-agent`: stdio bridge (default) or `--sim` run |
| `crates/mock-llm` | bin `mock-llm`: deterministic OpenAI/Anthropic-compatible streaming stub (axum) |

## Build / test

```sh
cd core
cargo build --workspace            # add --release for the Mac app
cargo test --workspace             # unit tests + E2E (in-process mock, both API modes)
cargo clippy --workspace --all-targets
```

## Run

```sh
# 1. mock LLM (default 127.0.0.1:30590; set MOCK_LLM_API_KEY to require a key)
./target/debug/mock-llm --port 30590 [--host 127.0.0.1] [--chunk-delay-ms 15]

# 2. agent against the built-in simulated desktop: NDJSON events on stdout, summary on stderr
SKYDIVE_LLM_BASE_URL=http://127.0.0.1:30590/v1 \
  ./target/debug/skydive-agent --sim --task "메모에 '안녕 Skydive' 라고 쓰고 저장해줘"
#   --deny                       answer confirm_request with approved=false
#   --interrupt "write 'B'" --interrupt-after 1   inject a user correction

# 3. real bridge (what the Swift host spawns): reads host messages on stdin
./target/debug/skydive-agent
```

Exit code: 0 when the task finished with `ok:true`, 1 otherwise, 2 on fatal error.
In `--sim`, `metrics.first_action_ms < metrics.total_ms` on the first step shows
pipelining: the first action is executed while the model is still streaming.

## Environment

| env | default |
|---|---|
| `SKYDIVE_LLM_BASE_URL` | `http://127.0.0.1:30590/v1` |
| `SKYDIVE_LLM_API_KEY` | unset (sent as `Authorization: Bearer`; Anthropic mode also `x-api-key`). Never logged. |
| `SKYDIVE_LLM_MODEL` | `qwen4-35b-a3b` |
| `SKYDIVE_LLM_API` | `openai` or `anthropic` |
| `SKYDIVE_REASONING_EFFORT` | `low`; set to empty string to omit the field |
| `SKYDIVE_ALLOW_HAN` | unset; `1` adds `vllm_xargs: {"allow_han": true}` |
| `SKYDIVE_MAX_TOKENS` | `1024` (clamped to 1..65536) |
| `SKYDIVE_MAX_STEPS` | `12` |
| `SKYDIVE_SEND_SCREENSHOT` | unset; `1` attaches `screenshot_png_b64` as an image part |
| `MOCK_LLM_API_KEY` | (mock only) require this key |

## How the loop works

Each step: `request_observation` → stream the LLM → every action object is parsed
at its closing brace and sent as `action` (or `confirm_request`) immediately →
after the stream ends and all `action_result`s are in, the next step starts.
`done`/`ask` cancel the rest of the stream. `interrupt` cancels the stream,
drops not-yet-sent actions, waits for in-flight results, appends
`User correction: <text>` to the task and re-plans. One `metrics` per LLM turn.

## Contract readings (where PROTOCOL.md is open)

- `done` / `ask` are not sent to the host as `action`; they end the task with
  `finished`. `ask` → `finished{ok:false, summary:"needs input: <question>"}`.
- A declined `confirm` ends the task with `finished{ok:false}` (and drops the
  rest of that turn); nothing after the gated action is executed.
- Actions parsed while a confirm is pending are queued and sent, in order, after approval.
- If any action of a turn failed, a `done` in the same turn is ignored and the model re-plans.
- Action ids are `s<step>a<n>`. `first_action_ms` counts the first `action` or `confirm_request`.
- `metrics.total_ms` is the LLM stream duration (until end/cancel), not including
  waiting for the last action results.
- LLM/HTTP failure: `error{message}` then `finished{ok:false}`.
- Safety gate: `irreversible:true`; or a click on an element whose label contains a
  risky keyword (send/delete/remove/purchase/pay/buy/submit/transfer/…, 전송/삭제/결제/송금/구매/…,
  English matched on word boundaries); or typed text containing such a keyword
  **and ending in a newline** (i.e. it submits); or `cmd+delete`-style keys.
- Mock policy: the quoted text is the **last** quoted span in the task, so an
  interrupt correction like `write 'B' instead` wins. The `reasoning` delta is only
  streamed on `/chat/completions` (not `/messages`).
- `reasoning_effort` is sent only in OpenAI mode (Anthropic `/messages` has no such field).
