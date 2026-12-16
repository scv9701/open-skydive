# open-skydive bridge protocol (v0)

> **v0.3 live mode** (one persistent session, screen diffs, settle, user takeover, warm-up) is
> specified in [LIVE.md §3](LIVE.md#3-protocol-v03-additions). Everything below still holds; a
> core switches to live mode on the first `utterance`.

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
| `SKYDIVE_MAX_STEPS` | `20` |
| `SKYDIVE_REOBSERVE_AFTER_NAV` | `1` (`0` disables cutting the batch after a screen-changing action) |
| `SKYDIVE_MEMORY_TURNS` | `16` earlier turns kept as conversation context |
| `SKYDIVE_SEND_SCREENSHOT` | unset; `1` sends `screenshot_png_b64` (live mode: region `crops`) as image parts (vision models only) |
| `SKYDIVE_ALLOW_INSECURE_HTTP` | unset; `1` lets the API key go over plain `http://` to a non-loopback host (otherwise the core refuses to start) |
| `SKYDIVE_CONTEXT_CHARS` | `120000`: live mode compacts the timeline into `<memory>` past this size |
| `SKYDIVE_SETTLE_MAX_MS` | `3000`: live mode's longest wait for the screen to settle after a screen-changing action |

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

---

# v0.2 additions: multi-turn

## Conversation memory across tasks

The core keeps **one conversation per `skydive-agent` process**. A host should keep the
process alive and send a new `start` for every new command; the core then sends the LLM
the previous turns of earlier tasks too, so follow-ups like "그다음 mac 폴더 열어줘" or
"아까 그 파일 다시 열어줘" work. `start` is only valid while no task is running (while a task
runs, send `interrupt` instead).

| type (host -> core) | fields | meaning |
|---|---|---|
| `reset` | – | forget the conversation (next `start` begins fresh) |

Action ids restart per task (`s1a1`, ...), so the host must clear any per-task id cache on `start`.

LLM request shape per turn (both APIs): `system`, then up to 16 earlier turns as alternating
`user` (that turn's message with the `<ui>` body replaced by `(omitted, N elements)`) and
`assistant` (the action lines that were actually dispatched, one JSON per line), then the
current full `user` message. The current user message may also contain
`<previous_tasks>` (one line per earlier task: `task => ok|failed: summary`).

## Re-observe after screen-changing actions

Within one LLM turn the core stops the stream right after dispatching an action that is
likely to change the screen, and requests a fresh observation before planning more:
`click` on anything except textfield/textarea/searchfield/combobox/checkbox/radiobutton/statictext,
`open_app`, `scroll`, `key` containing enter/return, or `type` text ending in `\n`.
History gets `(batch cut after a screen-changing action; plan the rest from the new UI)`.
Disable with `SKYDIVE_REOBSERVE_AFTER_NAV=0`.

## Simulated desktop: second app `Browser`

The simulated desktop now has two apps; `Notes` is frontmost at start, `open_app` with
name `Browser` / `Notes` (case-insensitive) switches. Unknown app => `ok=false`.

`Browser` shows a fake file browser of this repo. State: current path + back stack.
Tree: `/` = [README.md, core, mac, docs, scripts]; `/core` = [Cargo.toml, crates, README.md];
`/mac` = [Package.swift, README.md, Sources]; `/docs` = [ARCHITECTURE.md, PROTOCOL.md, RESEARCH.md];
`/scripts` = [e2e.sh, run-local-llm.sh, build-app.sh]; `/core/crates`, `/mac/Sources` = [] (empty dirs).
Names containing a `.` are files, others folders.

Elements, with ids `e{20*gen + i}` (i = 1, 2, ...) where `gen` counts navigations
(starts at 0, +1 on every successful link click or Back), so ids go stale after navigating:

| i | role | label | value |
|---|---|---|---|
| 1 | window | `open-skydive — <path>` | – |
| 2 | button | Back | – |
| 3 | statictext | path | current path, e.g. `/mac/README.md` |
| 4.. | link | entry name (folder page) | – |
| 4 | statictext | content (file page) | `# <file name>` |

click link => navigate (push current path on the back stack); click Back => pop (empty stack
=> `ok=false`, error `no history`); `scroll` => ok, no change; `key cmd+[` == Back.

## Mock LLM policy for Browser tasks

A task is a Browser task if it mentions an entry name of the tree (case-insensitive,
`README` matches `README.md`) or 폴더/folder/파일/file/열어/open, and no Notes quote/메모/note.
1. Ordered steps = mentions in the latest `<task>` of entry names (=> open) and of
   뒤로/back/돌아가 (=> back), in text order.
2. progress = number of lines in the latest `<history>` that are a `click` ending in `-> ok`.
3. if the `<ui>` app is not `Browser` => `{"action":"open_app","name":"Browser"}`.
4. else if progress >= steps => `done` with summary `Browser at <path>`.
5. else emit **all remaining steps at once** (naive batching), resolving each name against the
   current `<ui>` (Back => the Back button, open X => link labelled X; skip names not on the page).
   The core's re-observe rule cuts this after the first click; that is the point of the demo.
