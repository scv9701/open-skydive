# open-skydive bridge protocol (v0)

The Swift host (macOS app/CLI) spawns the Rust agent core `skydive-agent` as a
child process and talks to it over **stdio, newline-delimited JSON (NDJSON)**:
one JSON object per line, UTF-8, field `type` selects the message.
stderr of the child is free-form logs (never parsed).

Secrets: the host passes the LLM API key to the child **only via the
environment** (`SKYDIVE_LLM_API_KEY`), never on argv or in a message.

## Host (Swift) -> Core (Rust)

| type | fields | meaning |
|---|---|---|
| `start` | `task: string` | begin a task (one task at a time) |
| `observation` | `seq: u64`, `app: string`, `ui: [Element]`, `screenshot_png_b64?: string`, `note?: string` | answer to `request_observation` with same `seq` |
| `action_result` | `id: string`, `ok: bool`, `error?: string` | result of executing one `action` |
| `confirm` | `id: string`, `approved: bool` | answer to `confirm_request` |
| `interrupt` | `text: string` | user correction mid-task; core cancels the in-flight LLM stream and re-plans with this text appended |
| `shutdown` | – | exit cleanly |

`Element` = `{ "id": "e3", "role": "button", "label": "Save", "value"?: string, "frame"?: [x,y,w,h], "enabled"?: bool }`
(compact accessibility-tree node; `id` is only stable within one observation).

## Core (Rust) -> Host (Swift)

| type | fields | meaning |
|---|---|---|
| `ready` | `model: string`, `base_url: string` | core started, config loaded |
| `request_observation` | `seq: u64` | host must reply with `observation` |
| `action` | `id: string`, `step: u32`, `action: Action` | execute now. Emitted **as soon as the action line is parsed from the LLM stream** (pipelining), before the LLM response finishes |
| `confirm_request` | `id: string`, `action: Action`, `reason: string` | safety gate: irreversible action, host must ask the user and reply `confirm` |
| `metrics` | `step: u32`, `ttft_ms: u64`, `first_action_ms?: u64`, `total_ms: u64`, `actions: u32` | per LLM turn latency |
| `log` | `level: "debug"\|"info"\|"warn"`, `message: string` | human-readable progress |
| `finished` | `summary: string`, `steps: u32`, `ok: bool` | task done (or gave up) |
| `error` | `message: string` | fatal error for this task |

## Action (what the LLM emits, one JSON object per line)

```
{"action":"click","target":"e3"}
{"action":"type","text":"hello"}                // types into focused element
{"action":"key","keys":"cmd+s"}
{"action":"scroll","target":"e1","dy":-5}
{"action":"open_app","name":"Notes"}
{"action":"wait","ms":300}
{"action":"done","summary":"saved the note"}
{"action":"ask","question":"which file?"}       // ends the turn, surfaces to the user
```
Any action may carry `"irreversible": true`. The core's safety gate also flags
actions heuristically (labels/text containing send/delete/purchase/전송/삭제/결제
on the clicked target) and routes them through `confirm_request` instead of `action`.

## Loop

```
start -> request_observation(seq) -> observation
  -> LLM stream (system prompt + task + compact UI tree + history)
     -> for each complete action line: action / confirm_request  (executed while LLM keeps streaming)
  -> after the stream ends and all action_results are in: request_observation(seq+1) ...
  -> until `done` / `ask` / max_steps -> finished
```

## Config (env of the core)

| env | default |
|---|---|
| `SKYDIVE_LLM_BASE_URL` | `http://127.0.0.1:30590/v1` |
| `SKYDIVE_LLM_API_KEY` | (required for the real endpoint; mock accepts anything unless `MOCK_LLM_API_KEY` set) |
| `SKYDIVE_LLM_MODEL` | `qwen4-35b-a3b` |
| `SKYDIVE_LLM_API` | `openai` (`/chat/completions`) or `anthropic` (`/messages`) |
| `SKYDIVE_REASONING_EFFORT` | `low` (`none`/`low`/...; omitted => server default xhigh, slow) |
| `SKYDIVE_ALLOW_HAN` | unset; `1` adds `vllm_xargs: {"allow_han": true}` |
| `SKYDIVE_MAX_TOKENS` | `1024` (server cap 65536) |
| `SKYDIVE_MAX_STEPS` | `12` |
| `SKYDIVE_SEND_SCREENSHOT` | unset; `1` sends `screenshot_png_b64` as an image part (vision models only) |

## Prompt framing (core -> LLM) — the mock LLM relies on this

The core's latest user message for each turn contains:

```
<task>the user's task, plus any interrupt corrections</task>
<ui app="Notes">[ ...Element JSON array... ]</ui>
<history>previous actions and results, one per line</history>
```
The mock LLM reads the **last** `<task>` and the **last** `<ui ...>` across all messages.

## Simulated desktop (used for E2E without a Mac; implemented both in Rust `--sim` and in Swift `SimulatedDesktop`)

App `Notes`, elements:

| id | role | label | value |
|---|---|---|---|
| e1 | window | Untitled note | – |
| e2 | textfield | Note body | current text |
| e3 | button | Save | – |
| e4 | button | Delete note | – |
| e5 | statictext | status | `unsaved` / `saved` / `deleted` |

click e2 focuses it; `type` appends to the focused textfield (and sets status `unsaved`);
click e3 sets status `saved`; click e4 clears the text and sets status `deleted`;
`key cmd+s` == click e3. Unknown target => `action_result ok=false`.

## Mock LLM policy (deterministic)

1. task mentions delete/삭제 and status != deleted -> `{"action":"click","target":"<id of Delete note>","irreversible":true}`
2. else status is `saved` or `deleted` -> `{"action":"done","summary":"..."}`
3. else -> three lines: click the textfield, type the quoted text from the task
   ('…', "…", “…” or 「…」; default `Hello from open-skydive`), click Save.
Streamed as small SSE chunks (~4-8 chars, ~15 ms apart) so pipelining is visible.
