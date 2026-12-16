# open-skydive — Swift host (`mac/`)

Swift package `OpenSkydive`: the host side of open-skydive. It spawns the Rust core
`skydive-agent` and speaks the NDJSON protocol in [`../docs/PROTOCOL.md`](../docs/PROTOCOL.md).

| target | what | platforms |
|---|---|---|
| `SkydiveKit` | protocol types, `AgentBridge` (child process + pipes), `Session` driver, `Desktop` protocol, `SimulatedDesktop` (the sim Notes + Browser apps), `LLMConfig` (API key from env / Keychain) | macOS, Linux |
| `SkydiveMac` | `AXDesktop`: Accessibility-tree observation, AXPress / CGEvent click, type, keys, scroll, `open_app`, optional ScreenCaptureKit screenshot | macOS (empty module elsewhere) |
| `skydive` | CLI | macOS, Linux (`--sim` only) |
| `SkydiveApp` | floating SwiftUI HUD (task, Run/Stop, New conversation, live log, interrupt field) | macOS (prints a notice elsewhere) |

## Build the core first

```sh
cd ../core && cargo build          # produces target/debug/skydive-agent and mock-llm
```

## macOS (13+, Xcode 15+ / Swift 5.9+)

```sh
cd mac
swift build && swift test

# simulated desktop with the mock LLM (no permissions needed)
../core/target/debug/mock-llm --port 30590 &
SKYDIVE_LLM_BASE_URL=http://127.0.0.1:30590/v1 swift run skydive --sim --task "메모에 '안녕 Skydive' 라고 쓰고 저장해줘"

# real desktop (frontmost app), real LLM
swift run skydive --task "Open Notes and write 'hello'"
swift run SkydiveApp            # HUD window
```

Options: `--task` (repeatable), `--interactive`, `--sim`, `--yes` (auto-approve irreversible actions; otherwise you are asked y/N),
`--agent-path PATH`, `--screenshot` (macOS 14+). The agent is found via `--agent-path`,
`$SKYDIVE_AGENT_PATH`, `../core/target/debug/skydive-agent`, then `PATH`. Inside the .app
bundle only the bundled copy is used.
LLM settings are the core's `SKYDIVE_LLM_*` environment variables (see PROTOCOL.md).

### Permissions

- **Accessibility** (required for the real desktop): System Settings > Privacy & Security >
  Accessibility, enable the app that runs `skydive` (Terminal, iTerm, Xcode, or SkydiveApp),
  then restart that app. `skydive` checks `AXIsProcessTrusted` and shows the system prompt.
- **Screen Recording** (only for `--screenshot`): Privacy & Security > Screen Recording.

### API key

Resolved in this order and passed to the core **only via its environment**
(`SKYDIVE_LLM_API_KEY`); it is never printed, logged, written to disk or put on argv:

1. env `SKYDIVE_LLM_API_KEY`
2. macOS login Keychain, generic password, service `open-skydive`, account `llm-api-key`
   (override with `SKYDIVE_KEYCHAIN_SERVICE` / `SKYDIVE_KEYCHAIN_ACCOUNT`, or the app's
   `KeychainService` / `KeychainAccount` defaults):
   ```sh
   security add-generic-password -s open-skydive -a llm-api-key -w   # prompts for the key
   ```

The mock LLM accepts any key (or none).

## Multi-turn (follow-up commands)

The core keeps **one conversation per `skydive-agent` process** (PROTOCOL.md, "v0.2 additions"),
so the host keeps one agent and one `Session` alive and sends a new `start` per command; the LLM
then sees the earlier tasks and follow-ups like "뒤로 가서 mac 폴더 열어줘" work.

- **CLI, several tasks:** repeat `--task`; they run in order on the same agent and desktop:
  ```sh
  swift run skydive --sim --yes --task "README 열어줘" --task "뒤로 가서 mac 폴더 열어줘"
  ```
- **CLI, interactive:** `--interactive` (`-i`) reads more commands from stdin after any `--task`,
  one per line, in the same conversation. `/reset` forgets the conversation; an empty line or
  EOF quits. A per-task summary and the final state (the simulated desktop's Notes and Browser
  state with `--sim`) are printed at the end.
- **HUD app:** the agent is started on the first command and kept running. A command given while
  idle continues the conversation; one given while a task runs is still sent as a correction
  (`interrupt`). **New conversation** sends `reset`. **Stop** terminates the agent (the next
  command starts a new one, with a fresh conversation); quitting the app shuts it down.

The simulated desktop (`--sim`) has two apps, `Notes` (front at start) and `Browser` (a fake file
browser of this repo with Back and navigation-dependent element ids); `open_app` switches.

## Linux

No Mac APIs; the CLI always uses the simulated desktop. To install a Swift toolchain without
`download.swift.org`, `../scripts/install-swift-linux.sh` pulls the official `swift:6.2-noble`
image layers from Docker Hub into `/opt/swiftroot` (needs root for apt deps):

```sh
sudo ../scripts/install-swift-linux.sh
export PATH=/opt/swiftroot/usr/bin:$PATH
swift build && swift test
SKYDIVE_LLM_BASE_URL=http://127.0.0.1:30590/v1 swift run skydive --task "메모에 '안녕 Skydive' 라고 쓰고 저장해줘"
```

## How a run works

`Session` sends `start`, answers each `request_observation` from the `Desktop`, and executes every
`action` the moment its line arrives, while the core's LLM is still streaming. It replies
`action_result` for each one. A `confirm_request` goes to the confirmation handler (CLI prompt,
`--yes`, or an alert in the HUD) and is answered with `confirm`. If approved, the core then sends
the action as a normal `action` with the same id. The run ends on `finished`; on `error` the session keeps reading until the `finished` that
follows it and then throws, so nothing stale is left for the next run. `Session.run` may be
called again for the next command (never concurrently); action ids restart per task, so the
session clears its executed-id cache on every `start`.
