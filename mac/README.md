# open-skydive — Swift host (`mac/`)

Swift package `OpenSkydive`: the host side of open-skydive. It spawns the Rust core
`skydive-agent` and speaks the NDJSON protocol in [`../docs/PROTOCOL.md`](../docs/PROTOCOL.md).

| target | what | platforms |
|---|---|---|
| `SkydiveKit` | protocol types, `AgentBridge` (child process + pipes), `Session` driver, `Desktop` protocol, `SimulatedDesktop` (the sim Notes app), `LLMConfig` (API key from env / Keychain) | macOS, Linux |
| `SkydiveMac` | `AXDesktop`: Accessibility-tree observation, AXPress / CGEvent click, type, keys, scroll, `open_app`, optional ScreenCaptureKit screenshot | macOS (empty module elsewhere) |
| `skydive` | CLI | macOS, Linux (`--sim` only) |
| `SkydiveApp` | floating SwiftUI HUD (task, Run/Stop, live log, interrupt field) | macOS (prints a notice elsewhere) |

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

Options: `--sim`, `--yes` (auto-approve irreversible actions; otherwise you are asked y/N),
`--agent-path PATH`, `--screenshot` (macOS 14+). The agent is found via `--agent-path`,
`$SKYDIVE_AGENT_PATH`, `../core/target/debug/skydive-agent`, then `PATH`.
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
2. macOS login Keychain, generic password, service `nas-setup · ai · qwen4-api-key`, account `ai`:
   ```sh
   security add-generic-password -s "nas-setup · ai · qwen4-api-key" -a ai -w   # prompts for the key
   ```

The mock LLM accepts any key (or none).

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
the action as a normal `action` with the same id. The session ends on `finished`; `error` throws.
