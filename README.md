# open-skydive

OpenAI **Skydive**(실시간 computer use)를 로컬 LLM으로 흉내 내 보는 최소 PoC 목업입니다.
Swift(macOS 호스트) + Rust(에이전트 코어) + 로컬 LLM(`qwen4-35b-a3b`, OpenAI 호환 vLLM).

A minimal PoC of a Skydive-style, low-latency computer-use agent:
**Swift** host (Accessibility tree in, CGEvent actions out) talks NDJSON over stdio to a
**Rust** core that streams from a **local LLM** and dispatches each action the moment it is
parsed from the stream (pipelining), with a safety gate for irreversible actions and
mid-task interrupts.

```
┌──────────── Swift host (mac/) ────────────┐      stdio NDJSON       ┌────────── Rust core (core/) ──────────┐     HTTP SSE      ┌─────────────── LLM ───────────────┐
│ skydive CLI / SwiftUI HUD                 │  observation ─────────▶ │ agent loop · prompt · safety gate     │ ───────────────▶ │ local vLLM qwen4-35b-a3b (pgx, SSH)│
│ AXDesktop (AX tree, AXPress, CGEvent)     │  ◀───────── action (as  │ incremental action parser (pipelining)│ ◀─────────────── │  or mock-llm (tests, no network)   │
│ SimulatedDesktop (Linux/tests)            │      soon as parsed)    │ OpenAI /chat/completions | /messages  │                  └────────────────────────────────────┘
│ Keychain → env SKYDIVE_LLM_API_KEY        │  confirm / interrupt ─▶ │                                       │
└───────────────────────────────────────────┘                         └───────────────────────────────────────┘
```

## Layout

| path | what |
|---|---|
| `docs/PROTOCOL.md` | Swift ↔ Rust bridge contract, action grammar, sim desktop, mock policy |
| `docs/ARCHITECTURE.md` | components, turn sequence diagram, latency budget, security |
| `docs/RESEARCH.md` | what's known about Skydive, model/vLLM findings, next steps |
| `core/` | Rust workspace: `skydive-core` (lib), `skydive-agent` (bin), `mock-llm` (stub server) |
| `mac/` | Swift package: `SkydiveKit`, `SkydiveMac` (AX/CGEvent/ScreenCaptureKit), `skydive` CLI, `SkydiveApp` HUD |
| `scripts/e2e.sh` | end-to-end run against the mock LLM (no network, no key) |
| `scripts/run-local-llm.sh` | macOS: open the SSH tunnel, read the key from Keychain, run against the real LLM |

## Quick start

```bash
# 1) E2E with the stub LLM (works on macOS or Linux)
scripts/e2e.sh                                   # Swift → Rust → mock-llm, simulated Notes app
SKYDIVE_LLM_API=anthropic scripts/e2e.sh "메모를 삭제해줘"   # /v1/messages + confirm gate

# 2) Real local LLM on your Mac (tunnel to pgx + Keychain key)
scripts/run-local-llm.sh --sim "메모에 '안녕 Skydive' 라고 쓰고 저장해줘"   # real LLM, simulated desktop
scripts/run-local-llm.sh "TextEdit 새 문서에 '안녕' 이라고 써줘"            # real LLM, real desktop (needs Accessibility permission)
pkill -f "127.0.0.1:30590:192.168.1.5:30590"                              # close the tunnel
```

The API key is **never** stored in the repo: it is read from the macOS Keychain
(service `nas-setup · ai · qwen4-api-key`, account `ai`) or `SKYDIVE_LLM_API_KEY`, and handed
to the Rust core through its environment only. See `docs/PROTOCOL.md` for all `SKYDIVE_*` env vars
(`SKYDIVE_REASONING_EFFORT` defaults to `low`; `none|low|high|xhigh` are valid).

## Multi-turn

- **Within one command**: the core loops observe → act → observe. Right after an action that
  changes the screen (link/button click, Back, open_app, Enter, scroll) it cuts the LLM stream and
  re-reads the UI, so a command like "README 열고 뒤로 가서 mac 폴더 열어줘" runs one screen at a time
  and never clicks a stale element id.
- **Across commands**: one `skydive-agent` process keeps the conversation (last 16 turns + last 5
  task summaries), so follow-ups like "그다음 docs 폴더 열어줘" have context. The HUD app keeps the
  agent alive between voice commands; "New conversation" (or `/reset` in `skydive --interactive`)
  clears it. CLI: repeat `--task`, or `--interactive`.

## Live mode (v0.3): one persistent session

[docs/LIVE.md](docs/LIVE.md) has the reasoning, the protocol and measurements. In short:

- **One append-only timeline** per agent process instead of tasks + chat memory: what the user said,
  the screen (in full once, then only `<changes>` by stable element id), the actions and their
  results. Each request is the previous one plus new events, so vLLM's prefix cache covers almost
  all of it. Measured on `qwen4-35b-a3b`: an 11k-token UI costs 2.0 s to prefill cold and 0.1–0.2 s
  when only a delta is appended. Editing anything earlier in the prompt throws the whole cache away.
- **Settle instead of wait**: after a screen-changing action the host waits until the screen stops
  changing (screen stream when Screen Recording is allowed, else AX polling) and only then observes.
- **Regions**: observations carry the changed screen regions, and with vision on, crops of them
  (~100 tokens for 256×128) instead of full screenshots (~1k tokens).
- **Start before the user finishes**: when speech starts, the core observes and prefills the
  server cache while the user is still talking.
- **User takeover**: real mouse/keyboard input (or Stop) pauses the agent; the session lives on.
- Long sessions are compacted into `<memory>` (finished requests one line each, open ones repeated).

```bash
core/target/debug/skydive-agent --sim --live --task "메모에 '하나' 라고 써줘" --task "뒤에 ' 둘' 도 붙이고 저장해줘"
```

## Real-app robustness

From the first voice runs on a real Mac (Chrome + naver.com):

- **Loop guard**: the same actions on the same elements (compared by role + label, since ids change
  every observation) three turns in a row add a warning to the history; five stop the task as
  `stuck: …` instead of clicking one link until `max_steps`. History lines name the element:
  `{"action":"click","target":"e65"} [link "뉴스"] -> ok`.
- **Web pages**: elements scrolled out of view are dropped, and page content (below `AXWebArea`)
  gets the element budget ahead of browser tabs/toolbars (40 kept). Links whose name is only in
  child texts get that text as their label.
- **Target app**: the window server's front-most regular window, never the HUD itself, so clicking
  Stop does not make the agent look at its own panel. `open_app` activates through Launch Services
  (`activate(options:)` is ignored for background callers since macOS 14) and waits for the window.
- **Stop**: actions the agent had already sent are dropped once Stop is pressed.

## Status

- Verified (Linux CI-like box): `cargo test` (26), `cargo clippy` clean, `swift build` + `swift test` (16),
  Swift↔Rust↔mock E2E for OpenAI and Anthropic APIs, confirm gate, interrupt.
  First action is dispatched ~165 ms into a ~390 ms LLM turn on the mock.
- Verified on macOS 27.2 (Apple Silicon, Swift 6.4.4, Rust 1.94.1, 2026-12-16): `cargo test`, `swift build`
  (all targets incl. `AXDesktop`, `SkydiveApp`, Keychain lookup, no warnings) + `swift test`, both stub E2Es.
- Real `qwen4-35b-a3b` (vLLM via SSH tunnel), no prompt changes needed:

  | run | effort | ok | LLM turns | avg ttft | first action | wall |
  |---|---|---|---|---|---|---|
  | sim Notes: write + save | `low` | ✅ | 2 | 367 ms | 607 ms | 1.57 s |
  | sim Notes: write + save | `none` | ✅ | 4 (one action per turn) | 352 ms | ~430 ms | 2.17 s |
  | sim Notes: delete | `low` | gated → declined ✅ | 1 | – | – | 1.0 s |
  | real TextEdit: new doc, type text | `low` | ✅ (opened TextEdit itself) | 3 | 383 ms | 589 ms | 3.51 s |

  `low` batches several actions per turn, so it finishes sooner than `none` despite reasoning tokens.
