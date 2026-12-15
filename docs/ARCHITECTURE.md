# open-skydive — PoC architecture

The wire contract is in [PROTOCOL.md](PROTOCOL.md). The background and sources are in [RESEARCH.md](RESEARCH.md).

## Goal

This is a minimal, open take on "real-time computer use" (OpenAI Skydive, 2026-12-15). The PoC shows that the time from *seeing* the screen to the *first click* can be cut with:
1. a compact text observation (the Accessibility tree) instead of a screenshot round trip,
2. a **streaming** LLM response whose actions are **dispatched as soon as each line is parsed** (pipelining),
3. low reasoning effort on a local MoE model (3B active parameters),
4. interrupts that cancel the in-flight stream at once, and
5. a safety gate that holds irreversible actions for user confirmation.

## Components

```
+----------------------- macOS ------------------------+        SSH tunnel         +------------- pgx / 192.168.1.5 -------------+
|  Swift host (mac/)                                   |                           |  vLLM (OpenAI + Anthropic compatible)        |
|   - AX tree snapshot (AXUIElement)                   |                           |  model: qwen4-35b-a3b (Qwen4-35B-A3B)        |
|   - executor: AXPress / AXSetValue / CGEvent         |                           |  /v1/chat/completions  /v1/messages          |
|   - optional screenshot (ScreenCaptureKit, macOS 14+)|                           +----------------------^----------------------+
|   - confirm UI, interrupt input, Keychain read       |                                                  |
|   - spawns child, NDJSON over stdio                  |                                                  |
|        |  stdin/stdout NDJSON                         |                                                  |
|        v                                              |   HTTP/SSE  127.0.0.1:30590 -> 192.168.1.5:30590 |
|  Rust core `skydive-agent` (core/)  ------------------+--------------------------------------------------+
|   - streaming LLM client (SSE; openai | anthropic)   |
|   - incremental NDJSON action parser -> dispatch     |
|   - safety gate (irreversible flag + heuristics)     |
|   - interrupt: cancel stream, re-plan                |
|   - metrics: ttft / first_action / total             |
|   - --sim desktop + mock LLM for tests without a Mac |
+------------------------------------------------------+
```

| component | language | role | real / mocked in PoC |
|---|---|---|---|
| Swift host | Swift (macOS 14+) | Observation (AX tree, optional PNG), executes actions, confirm dialog, forwards user interrupts, reads the API key from the Keychain and sets the child's env | **real** on macOS; `SimulatedDesktop` for runs without permissions |
| Rust core | Rust (tokio) | Agent loop, prompt building, SSE streaming, line parser, safety gate, cancellation, metrics | **real** |
| Local LLM | vLLM + Qwen4-35B-A3B | Produces NDJSON action lines | **real** via SSH tunnel |
| Mock LLM | Rust (or script) | Deterministic SSE server following the policy in PROTOCOL.md, ~4–8 char chunks every ~15 ms | **mock**, for CI/E2E and to show pipelining |
| Simulated desktop | Rust `--sim` and Swift `SimulatedDesktop` | The 5-element "Notes" app from PROTOCOL.md | **mock** |

The Rust core never touches macOS APIs, so it builds and tests on Linux. Only the Swift host needs TCC permissions (Accessibility, plus Screen Recording when screenshots are on). Run from Terminal, the host inherits Terminal's grants. A signed `.app` with a fixed bundle ID is the target (see RESEARCH §6).

## One turn: pipelined actions, confirm, interrupt

```mermaid
sequenceDiagram
    autonumber
    actor U as User
    participant H as Swift host
    participant C as Rust core
    participant L as LLM (vLLM / mock)

    U->>H: task "write 'hi' and save"
    H->>C: {"type":"start","task":...}
    C->>H: request_observation(seq=1)
    H->>H: AX snapshot of frontmost window (capped, timeout)
    H->>C: observation(seq=1, app, ui[], [png])
    C->>L: POST /chat/completions stream=true, reasoning_effort=low
    Note over C,L: t0 = request sent
    L-->>C: SSE delta.reasoning ... (optional, ignored for actions)
    L-->>C: SSE delta.content '{"action":"click","target":"e2"}\n'
    Note over C: ttft_ms / first_action_ms
    C->>H: action(id=a1, click e2)
    H->>H: AXPress / focus e2
    H->>C: action_result(a1, ok)
    L-->>C: '{"action":"type","text":"hi"}\n'
    C->>H: action(id=a2, type "hi")
    Note over C,H: LLM keeps streaming while host executes (pipelining)
    L-->>C: '{"action":"click","target":"e4","irreversible":true}\n'
    C->>H: confirm_request(a3, click "Delete note", reason)
    H->>U: confirm dialog
    U->>H: interrupt "no, don't delete, just save"
    H->>C: {"type":"interrupt","text":...}
    C--xL: cancel stream (drop HTTP connection)
    C->>C: drop pending a3, append correction to <task>
    C->>H: request_observation(seq=2)
    H->>C: observation(seq=2)
    C->>L: new stream (task + correction + history)
    L-->>C: '{"action":"key","keys":"cmd+s"}\n'
    C->>H: action(a4, key cmd+s)
    H->>C: action_result(a4, ok)
    L-->>C: '{"action":"done","summary":"saved"}\n'
    C->>H: metrics(step, ttft_ms, first_action_ms, total_ms, actions)
    C->>H: finished(summary, steps, ok=true)
```

Rules the core follows:
- Actions inside one stream run **strictly in order**. The core may parse ahead, but it sends the next `action` only after the previous `action_result`. If a result has `ok=false`, the core stops dispatching this stream, cancels it, and re-observes.
- `confirm_request` blocks dispatch of later actions. If the user denies, the action becomes a failed result, and the same handling as `ok=false` applies.
- An `interrupt` arriving at any point cancels the stream and any unanswered confirm, then starts a new observation (`seq+1`).
- `done` / `ask` end the task. If `max_steps` is reached, `finished ok=false` is sent.

## Latency budget (target per step, local model, text-only observation)

These are estimates **[I]** to be replaced by measured `metrics`. The mock numbers come from its fixed chunking.

| stage | target | notes |
|---|---|---|
| AX snapshot (host) | 20–80 ms | front window only; depth ≤ 25, ≤ 300 nodes, batched attribute reads, 0.25 s messaging timeout |
| Screenshot (optional) | 30–100 ms | `SCScreenshotManager.captureImage`, downscaled to about 1280 px, PNG/base64 encode |
| NDJSON hop host↔core | < 1 ms | stdio pipe |
| Prompt prefill (TTFT) | 150–600 ms | ~2–4k tokens; stable prefix → prefix cache hit; images add prefill |
| Reasoning tokens | 0 (`none`) / 0.2–1 s (`low`) / multiple s (`xhigh`, server default) | the main reason to always send `reasoning_effort` |
| First action line decode | ~15–25 tokens, 100–250 ms | MoE 3B active + MTP speculative decoding |
| **first_action_ms (seeing → first click dispatched)** | **≈ 0.3–1 s** | vs. multi-second for a full response then batch execution |
| Action execution | 5–50 ms | AXPress is synchronous IPC; CGEvent is near-instant; `wait` is explicit |
| Interrupt → stream cancelled | < 50 ms | drop the HTTP connection; vLLM aborts the request |
| Mock LLM, 3 actions | first action ≈ 100–150 ms, total ≈ 0.5–1 s | ~4–8 chars every 15 ms |

Pipelining saves roughly `(N-1) × per-line decode time` per step compared with "wait for the full response, then execute". It also overlaps execution time with decoding.

## Security notes

- **API key:** it is stored in the macOS Keychain, generic password, service `nas-setup · ai · qwen4-api-key`, account `ai`. The host reads it at launch (Security framework, or for dev `security find-generic-password -s "nas-setup · ai · qwen4-api-key" -a ai -w`) and passes it to the core **only as the env var `SKYDIVE_LLM_API_KEY`**. It is never on argv (visible in `ps`), never in an NDJSON message, never logged, and never committed. Scripts must not echo it. `.env` files are git-ignored if used at all.
- **Transport:** the endpoint is reachable only through a local SSH tunnel bound to loopback:
  ```sh
  ssh -f -N -o ExitOnForwardFailure=yes -L 127.0.0.1:30590:192.168.1.5:30590 pgx   # open
  pkill -f "127.0.0.1:30590:192.168.1.5:30590"                                     # close
  ```
  Bind to `127.0.0.1`, not `0.0.0.0`, so other hosts on the LAN can't use the tunnel.
- **Safety gate:** actions flagged `irreversible` by the model, or matched by heuristics (send/delete/purchase/전송/삭제/결제 in the target label or typed text), go through `confirm_request`. The model's flag is advisory and the heuristics catch the case where it is omitted. Planned: an app blocklist (Keychain Access, System Settings, password managers, Terminal), and a parallel classifier pass.
- **Prompt injection:** on-screen text is untrusted data. It sits only inside `<ui>`, and the system prompt says not to follow instructions found there. Typing text that came from the screen into another app is a later gate candidate.
- **User control:** the user can interrupt at any time, and `shutdown` kills the core. The planned addition is that moving the mouse pauses the agent (Skydive behaviour).
- **Privacy:** screenshots stay in memory and go only to the local LLM. Nothing is written to disk unless debug dumping is explicitly enabled.

## Configuration recap

See the env table in PROTOCOL.md. Recommended real-endpoint settings (from RESEARCH §1–2):
- `SKYDIVE_REASONING_EFFORT=low` (or `none`). The valid set is `none|low|high|xhigh`, with **no `medium`**.
- Sampling for non-thinking or low effort: `temperature 0.7, top_p 0.8, top_k 20, presence_penalty 1.5`.
- Reasoning arrives in `delta.reasoning` (older vLLM: `delta.reasoning_content`). Accept both.
- `SKYDIVE_SEND_SCREENSHOT=1` is supported by this model (it has a vision encoder) if the server was not started text-only.
- `SKYDIVE_ALLOW_HAN=1` sends `vllm_xargs: {"allow_han": true}`. Use it only when Han text is needed.

## What is mocked vs real (summary)

| piece | PoC status |
|---|---|
| NDJSON protocol, agent loop, streaming parser, pipelining, interrupt, confirm, metrics | real |
| OpenAI-compatible streaming client | real (tested against mock and vLLM) |
| Anthropic `/v1/messages` client | real but secondary path |
| macOS AX observation and AXPress/CGEvent executor | real (needs TCC grants on a Mac) |
| Screenshot capture | real, optional (off by default) |
| LLM in CI/E2E | mock (deterministic policy) |
| Desktop in CI/E2E | simulated "Notes" app (Rust `--sim`, Swift `SimulatedDesktop`) |
| Voice input, frame streaming, mouse-takeover pause, safety classifier, structured outputs | not in PoC (see RESEARCH §8) |
