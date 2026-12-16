# CoupangPilot Phase 1: Foundation — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stand up the Electron shell with an embedded BrowserView that loads Coupang Wing, a Rust agent core (open-skydive fork) communicating over NDJSON, Claude API as the LLM backend, and a minimal chat UI — the vertical slice that proves the architecture end to end.

**Architecture:** Electron main process manages a BrowserView (Coupang Wing) and spawns the Rust agent binary over stdio (NDJSON). The agent reads accessibility-tree snapshots from the Electron host, sends them to Claude API, and streams back actions. A React renderer provides a chat panel where the seller types commands. macOS-only for Phase 1; Windows native modules come in Phase 4.

**Tech Stack:** Electron 33+, React 19, TypeScript 5, Vite, Rust (tokio, reqwest, serde), N-API (napi-rs), Claude API (claude-sonnet-5-5), better-sqlite3.

**Spec:** `docs/superpowers/specs/2026-12-16-coupang-seller-agent-design.md`

## Global Constraints

- Electron ≥ 33 (Chromium ≥ 130)
- Node 20 LTS
- Rust stable (1.84+)
- macOS 14+ (Sonoma) for Phase 1
- All native addons via napi-rs (prebuild for arm64 + x64)
- BrowserView must NOT use CDP — screen reading via OS accessibility APIs only
- No DOM injection into BrowserView content
- Claude API key stored in Electron safeStorage, never plaintext on disk
- NDJSON protocol compatible with open-skydive's existing `HostMsg`/`CoreMsg` types

## Review Focus

1. **BrowserView cookie isolation** — Coupang login session must persist across app restarts but never leave the local machine; a seller expects their session to survive a quit-and-reopen.
2. **NDJSON framing on partial reads** — If the Rust process sends a 50 KB observation and the pipe delivers it in chunks, the bridge must buffer until `\n` before parsing; a half-parsed JSON line crashes the agent loop.
3. **Claude API timeout under large context** — An append-only timeline at 120 K chars can produce 4-second TTFT; a 15-second hard timeout with no retry would drop valid responses.
4. **Accessibility tree on minimized BrowserView** — macOS AXUIElement returns empty children when the containing window is not on screen; the host should refuse to read AX while the BrowserView is hidden.
5. **Electron auto-updater code signature** — An unsigned build silently fails `autoUpdater.checkForUpdates()`; Phase 1 must at minimum log a warning so local dev builds don't stall on a silent no-op.

---

## File Structure

```
coupang-pilot/
├── package.json
├── tsconfig.json
├── vite.config.ts                  # Vite for renderer
├── electron-builder.yml            # Build/packaging config
├── src/
│   ├── main/                       # Electron main process
│   │   ├── index.ts                # App lifecycle, single-instance lock
│   │   ├── wing-view.ts            # BrowserView management (create, navigate, cookie persistence)
│   │   ├── agent-bridge.ts         # Spawn Rust binary, NDJSON read/write, reconnect
│   │   ├── ax-reader.ts            # N-API wrapper: read AX tree from BrowserView
│   │   ├── native-input.ts         # N-API wrapper: CGEvent mouse/keyboard
│   │   └── ipc-handlers.ts         # preload ↔ main IPC channel definitions
│   ├── preload/
│   │   └── index.ts                # contextBridge exposing safe API to renderer
│   ├── renderer/                   # React app
│   │   ├── index.html
│   │   ├── main.tsx
│   │   ├── App.tsx                 # Layout: chat panel + status bar
│   │   ├── Chat.tsx                # Message list + input box
│   │   ├── MessageBubble.tsx       # One message (user or agent)
│   │   └── styles.css
│   └── native/                     # napi-rs crate
│       ├── Cargo.toml
│       ├── src/
│       │   ├── lib.rs              # napi entry: register ax_read + input functions
│       │   ├── ax.rs               # AXUIElement → Element[] JSON
│       │   └── input.rs            # CGEvent: moveMouse, click, type, scroll
│       └── build.rs
├── agent/                          # Symlink or submodule → open-skydive/core
│   └── (Rust agent binary, NDJSON over stdio)
└── tests/
    ├── agent-bridge.test.ts        # NDJSON framing, spawn/kill lifecycle
    ├── wing-view.test.ts           # BrowserView creation, cookie persistence
    └── chat.test.tsx               # React component rendering
```

---

### Task 1: Electron Project Scaffold + BrowserView

**Files:**
- Create: `coupang-pilot/package.json`, `coupang-pilot/tsconfig.json`, `coupang-pilot/vite.config.ts`, `coupang-pilot/electron-builder.yml`
- Create: `coupang-pilot/src/main/index.ts`, `coupang-pilot/src/main/wing-view.ts`
- Create: `coupang-pilot/src/preload/index.ts`
- Create: `coupang-pilot/src/renderer/index.html`, `coupang-pilot/src/renderer/main.tsx`, `coupang-pilot/src/renderer/App.tsx`
- Test: `coupang-pilot/tests/wing-view.test.ts`

**Interfaces:**
- Consumes: nothing (first task)
- Produces:
  - `WingView` class: `create(mainWindow: BrowserWindow): BrowserView`, `navigate(url: string): void`, `getBounds(): Rectangle`, `isReady(): boolean`
  - Cookie persistence: `saveCookies(): Promise<void>`, `restoreCookies(): Promise<void>` (cookies stored via Electron `session.cookies` to a local encrypted file via `safeStorage`)
  - IPC channel `wing:status` → renderer receives `{ url: string, loading: boolean }`

- [ ] **Step 1: Initialize the Electron + Vite project**

```bash
mkdir coupang-pilot && cd coupang-pilot
npm init -y
npm install electron electron-builder --save-dev
npm install vite @vitejs/plugin-react react react-dom --save
npm install typescript @types/react @types/react-dom --save-dev
```

Configure `package.json` main: `"src/main/index.ts"`, scripts: `"dev": "electron-vite dev"`, `"build": "electron-vite build && electron-builder"`.

- [ ] **Step 2: Write `src/main/index.ts` — app lifecycle**

Single-instance lock via `app.requestSingleInstanceLock()`. On ready: create `BrowserWindow` (1200×800, titleBarStyle `hiddenInset`), load renderer via Vite dev server URL or file path. On `before-quit`: call `wingView.saveCookies()`. Enable `--force-renderer-accessibility` via `app.commandLine.appendSwitch`.

- [ ] **Step 3: Write `src/main/wing-view.ts` — `WingView` class**

`create()`: `new BrowserView({ webPreferences: { sandbox: true, contextIsolation: true } })`, attach to window right half (50% width). `navigate()`: `webContents.loadURL(url)`, default `https://seller.coupang.com`. Cookie persistence: on save, `session.defaultSession.cookies.get({})` → filter domain `.coupang.com` → encrypt with `safeStorage.encryptString(JSON.stringify(cookies))` → write to `app.getPath('userData')/wing-cookies.enc`. On restore, decrypt → `session.defaultSession.cookies.set()` each.

- [ ] **Step 4: Write a minimal renderer in `src/renderer/`**

`App.tsx`: two-panel layout. Left panel: placeholder "Chat" text. Right panel: `<webview>` tag is NOT used — the BrowserView is managed by main process, so right panel just shows a status bar ("Wing: loading…" / "Wing: seller.coupang.com") via IPC `wing:status`.

- [ ] **Step 5: Write the failing test for BrowserView cookie persistence**

```typescript
// tests/wing-view.test.ts
import { test, expect } from 'vitest';
import { WingView } from '../src/main/wing-view';

test('saveCookies and restoreCookies round-trip', async () => {
  // Mock Electron session.cookies and safeStorage
  const cookies = [{ name: 'sid', value: 'abc', domain: '.coupang.com' }];
  const wingView = new WingView(mockSession, mockSafeStorage);
  await wingView.saveCookies(cookies);
  const restored = await wingView.restoreCookies();
  expect(restored).toEqual(cookies);
});

test('navigate sets URL and emits status', async () => {
  const wingView = new WingView(mockSession, mockSafeStorage);
  const events: any[] = [];
  wingView.on('status', (s) => events.push(s));
  await wingView.navigate('https://seller.coupang.com');
  expect(events[0].url).toBe('https://seller.coupang.com');
});
```

- [ ] **Step 6: Run test to verify it fails**

Run: `cd coupang-pilot && npx vitest run tests/wing-view.test.ts`
Expected: FAIL — `WingView` not implemented yet.

- [ ] **Step 7: Implement `WingView` to pass tests**

- [ ] **Step 8: Run test to verify it passes**

Run: `npx vitest run tests/wing-view.test.ts`
Expected: PASS

- [ ] **Step 9: Run the app manually to verify BrowserView loads**

Run: `npm run dev`
Expected: Electron window opens, right half shows Coupang Wing login page.

- [ ] **Step 10: Commit**

```bash
git add -A
git commit -m "feat: electron scaffold with BrowserView loading Coupang Wing"
```

---

### Task 2: Agent Bridge — NDJSON over stdio

**Files:**
- Create: `coupang-pilot/src/main/agent-bridge.ts`
- Test: `coupang-pilot/tests/agent-bridge.test.ts`

**Interfaces:**
- Consumes: `WingView.isReady()` from Task 1
- Produces:
  - `AgentBridge` class: `spawn(binaryPath: string): void`, `send(msg: HostMsg): void`, `on('core-msg', (msg: CoreMsg) => void)`, `kill(): void`
  - Types `HostMsg` and `CoreMsg` as TypeScript interfaces matching open-skydive's `protocol.rs` (see spec)
  - Handles partial line buffering: accumulates chunks until `\n`, then `JSON.parse` each line

- [ ] **Step 1: Write failing test for NDJSON line buffering**

```typescript
// tests/agent-bridge.test.ts
import { test, expect } from 'vitest';
import { NdjsonParser } from '../src/main/agent-bridge';

test('buffers partial lines and emits complete JSON', () => {
  const parser = new NdjsonParser();
  const results: any[] = [];
  parser.on('line', (obj) => results.push(obj));

  // Simulate chunked delivery of: {"type":"ready","model":"test","base_url":"http://x"}\n
  const full = '{"type":"ready","model":"test","base_url":"http://x"}\n';
  parser.feed(full.slice(0, 20));
  expect(results).toHaveLength(0);
  parser.feed(full.slice(20));
  expect(results).toHaveLength(1);
  expect(results[0].type).toBe('ready');
});

test('handles multiple lines in one chunk', () => {
  const parser = new NdjsonParser();
  const results: any[] = [];
  parser.on('line', (obj) => results.push(obj));

  parser.feed('{"type":"log","level":"info","message":"a"}\n{"type":"log","level":"info","message":"b"}\n');
  expect(results).toHaveLength(2);
});
```

- [ ] **Step 2: Run test to verify it fails**

Run: `npx vitest run tests/agent-bridge.test.ts`
Expected: FAIL — `NdjsonParser` not defined.

- [ ] **Step 3: Implement `NdjsonParser` and `AgentBridge`**

`NdjsonParser`: EventEmitter. `feed(chunk: string)`: append to buffer, split on `\n`, parse each complete line, emit `'line'`. Discard empty lines.

`AgentBridge`: `spawn(path)`: `child_process.spawn(path, { stdio: ['pipe', 'pipe', 'inherit'] })`. Pipe `stdout` through `NdjsonParser`. `send(msg)`: `JSON.stringify(msg) + '\n'` to `stdin`. On process exit: emit `'exit'`, auto-restart with backoff (1s, 2s, 4s, max 10s, max 3 retries).

- [ ] **Step 4: Run test to verify it passes**

Run: `npx vitest run tests/agent-bridge.test.ts`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add src/main/agent-bridge.ts tests/agent-bridge.test.ts
git commit -m "feat: NDJSON agent bridge with line buffering and auto-restart"
```

---

### Task 3: Claude API Backend in Rust Core

**Files:**
- Modify: `open-skydive/core/crates/skydive-core/src/config.rs`
- Modify: `open-skydive/core/crates/skydive-core/src/llm.rs`
- Test: existing tests in `config.rs` + new test

**Interfaces:**
- Consumes: `Config` struct, `LlmClient::stream()` (existing)
- Produces:
  - `Config` defaults changed: `base_url` → `https://api.anthropic.com/v1`, `model` → `claude-sonnet-4-5-20250514`, `api` → `ApiMode::Anthropic`, `max_tokens` → `4096`
  - `LlmClient::stream()` works against Claude API without vLLM local server
  - `Config::api_key` required when using Anthropic mode (error if missing)

- [ ] **Step 1: Write failing test for new Claude defaults**

```rust
// In config.rs tests
#[test]
fn claude_defaults() {
    let c = cfg(&[
        ("SKYDIVE_LLM_API", "anthropic"),
        ("SKYDIVE_LLM_BASE_URL", "https://api.anthropic.com/v1"),
        ("SKYDIVE_LLM_API_KEY", "sk-ant-test"),
        ("SKYDIVE_LLM_MODEL", "claude-sonnet-4-5-20250514"),
    ]).unwrap();
    assert_eq!(c.api, ApiMode::Anthropic);
    assert_eq!(c.base_url, "https://api.anthropic.com/v1");
    assert_eq!(c.model, "claude-sonnet-4-5-20250514");
    assert!(c.api_key.is_some());
}

#[test]
fn anthropic_requires_api_key() {
    // Anthropic mode to a non-local URL without a key should warn but not error
    // (the LLM call itself will fail with 401)
    let c = cfg(&[
        ("SKYDIVE_LLM_API", "anthropic"),
        ("SKYDIVE_LLM_BASE_URL", "https://api.anthropic.com/v1"),
    ]);
    assert!(c.is_ok()); // config parses fine, runtime will error
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd open-skydive/core && cargo test -p skydive-core config::tests`
Expected: test passes (config already supports anthropic), proceed to LLM test.

- [ ] **Step 3: Write integration test for Claude API Anthropic request body**

```rust
// In llm.rs tests
#[test]
fn anthropic_request_body_shape() {
    let cfg = Config {
        api: ApiMode::Anthropic,
        model: "claude-sonnet-4-5-20250514".into(),
        api_key: Some("test-key".into()),
        base_url: "https://api.anthropic.com/v1".into(),
        max_tokens: 4096,
        ..Config::default()
    };
    let prompt = Prompt {
        system: "You are a Coupang Wing agent.".into(),
        messages: vec![ChatMsg::user("오늘 매출 얼마야?")],
        max_tokens: None,
    };
    let body = build_anthropic_body(&cfg, &prompt);
    assert_eq!(body["model"], "claude-sonnet-4-5-20250514");
    assert_eq!(body["system"], "You are a Coupang Wing agent.");
    assert_eq!(body["max_tokens"], 4096);
    assert!(body["messages"][0]["content"].is_string() || body["messages"][0]["content"].is_array());
}
```

- [ ] **Step 4: Extract `build_anthropic_body` as a testable function in `llm.rs`**

Currently the request body is built inline in the streaming function. Extract to `fn build_anthropic_body(cfg: &Config, prompt: &Prompt) -> Value` and `fn build_openai_body(cfg: &Config, prompt: &Prompt) -> Value` for testability.

- [ ] **Step 5: Run tests to verify they pass**

Run: `cargo test -p skydive-core`
Expected: PASS

- [ ] **Step 6: Update default config for CoupangPilot use case**

In `config.rs`, change `DEFAULT_BASE_URL` to `https://api.anthropic.com/v1`, `DEFAULT_MODEL` to `claude-sonnet-4-5-20250514`, default `api` to `ApiMode::Anthropic`, default `max_tokens` to `4096`. Keep the env-var overrides working.

- [ ] **Step 7: Run all existing tests to verify nothing breaks**

Run: `cargo test -p skydive-core`
Expected: Some tests that hardcode old defaults may need updating. Fix them.

- [ ] **Step 8: Commit**

```bash
git add core/crates/skydive-core/src/config.rs core/crates/skydive-core/src/llm.rs
git commit -m "feat: Claude API as default LLM backend, extract request body builders"
```

---

### Task 4: Native macOS Accessibility Reader (napi-rs)

**Files:**
- Create: `coupang-pilot/src/native/Cargo.toml`, `coupang-pilot/src/native/src/lib.rs`, `coupang-pilot/src/native/src/ax.rs`
- Create: `coupang-pilot/src/main/ax-reader.ts`
- Test: manual verification (AX requires a running app + screen capture permission)

**Interfaces:**
- Consumes: `WingView` from Task 1 (needs the BrowserView's native window handle / PID)
- Produces:
  - N-API function `readAccessibilityTree(pid: number): Element[]` where `Element` matches open-skydive's `protocol::Element` (`{ id, role, label, value?, frame?, enabled? }`)
  - TypeScript wrapper `axReader.read(wingView: WingView): Promise<Element[]>`

- [ ] **Step 1: Create napi-rs crate scaffold**

```toml
# coupang-pilot/src/native/Cargo.toml
[package]
name = "coupang-native"
version = "0.1.0"
edition = "2021"

[lib]
crate-type = ["cdylib"]

[dependencies]
napi = { version = "2", features = ["napi6"] }
napi-derive = "2"
serde = { version = "1", features = ["derive"] }
serde_json = "1"
core-foundation = "0.10"

[build-dependencies]
napi-build = "2"
```

- [ ] **Step 2: Implement `ax.rs` — AXUIElement tree walker**

`readAccessibilityTree(pid: i32) -> Vec<Element>`:
1. `AXUIElementCreateApplication(pid)` to get app-level AX element
2. Recursively walk children via `AXUIElementCopyAttributeValue` for `kAXChildrenAttribute`
3. For each element: read `kAXRoleAttribute`, `kAXTitleAttribute` (or `kAXDescriptionAttribute`), `kAXValueAttribute`, `kAXFrameAttribute` (via `AXValueGetValue`)
4. Assign incremental IDs (`e0`, `e1`, …)
5. Budget: max 500 elements (matching open-skydive's `ElementBudget`)
6. Return as `Vec<Element>` serialized to match open-skydive's JSON shape

- [ ] **Step 3: Register as N-API function in `lib.rs`**

```rust
#[napi]
pub fn read_accessibility_tree(pid: i32) -> napi::Result<String> {
    let elements = ax::read_tree(pid)?;
    Ok(serde_json::to_string(&elements).unwrap())
}
```

- [ ] **Step 4: Write `ax-reader.ts` TypeScript wrapper**

```typescript
import native from '../native/index.node';
import type { Element } from './types';

export function readAXTree(pid: number): Element[] {
  const json = native.readAccessibilityTree(pid);
  return JSON.parse(json);
}
```

- [ ] **Step 5: Build and manually test**

```bash
cd coupang-pilot/src/native && npm run build
# In Electron dev console:
# const elements = readAXTree(wingView.webContents.getOSProcessId());
# console.log(elements.length, elements[0]);
```

Expected: Array of elements with roles like `AXWebArea`, `AXGroup`, `AXButton`, `AXTextField`.

- [ ] **Step 6: Commit**

```bash
git add src/native/ src/main/ax-reader.ts
git commit -m "feat: macOS AX tree reader via napi-rs for BrowserView"
```

---

### Task 5: Native macOS Input Simulation (napi-rs)

**Files:**
- Create: `coupang-pilot/src/native/src/input.rs`
- Modify: `coupang-pilot/src/native/src/lib.rs` (register new functions)
- Create: `coupang-pilot/src/main/native-input.ts`
- Test: manual verification (input simulation requires Accessibility permission)

**Interfaces:**
- Consumes: Element `frame` coordinates from Task 4 AX reader
- Produces:
  - N-API functions: `mouseMove(x: f64, y: f64)`, `mouseClick(x: f64, y: f64)`, `keyType(text: string)`, `keyPress(keys: string)`, `scroll(x: f64, y: f64, dy: i32)`
  - TypeScript wrapper `nativeInput.click(x, y)`, `.type(text)`, `.press(keys)`, `.scroll(x, y, dy)`
  - All input via CGEvent (OS-level, produces `isTrusted: true` browser events)

- [ ] **Step 1: Implement `input.rs` — CGEvent wrappers**

`mouseMove(x, y)`: `CGEventCreateMouseEvent(kCGEventMouseMoved, CGPoint{x, y}, kCGMouseButtonLeft)` → `CGEventPost(kCGHIDEventTap, event)`.

`mouseClick(x, y)`: post `kCGEventLeftMouseDown` then `kCGEventLeftMouseUp` with 60-100ms gap (randomized).

`keyType(text)`: for each character, create `CGEventCreateKeyboardEvent` with the keycode, posting keydown+keyup. For Unicode (한글), use `CGEventKeyboardSetUnicodeString`.

`keyPress(keys)`: parse modifier string ("cmd+a" → kCGEventFlagMaskCommand + 'a' keycode), post.

`scroll(x, y, dy)`: `CGEventCreateScrollWheelEvent2` at the given position.

- [ ] **Step 2: Register in `lib.rs`**

```rust
#[napi]
pub fn mouse_move(x: f64, y: f64) -> napi::Result<()> { input::mouse_move(x, y) }
#[napi]
pub fn mouse_click(x: f64, y: f64) -> napi::Result<()> { input::mouse_click(x, y) }
#[napi]
pub fn key_type(text: String) -> napi::Result<()> { input::key_type(&text) }
#[napi]
pub fn key_press(keys: String) -> napi::Result<()> { input::key_press(&keys) }
#[napi]
pub fn scroll(x: f64, y: f64, dy: i32) -> napi::Result<()> { input::scroll(x, y, dy) }
```

- [ ] **Step 3: Write `native-input.ts` TypeScript wrapper**

```typescript
import native from '../native/index.node';

export const nativeInput = {
  async click(x: number, y: number): Promise<void> {
    native.mouseMove(x, y);
    await sleep(randomInt(30, 150));
    native.mouseClick(x, y);
  },
  async type(text: string): Promise<void> {
    for (const ch of text) {
      native.keyType(ch);
      await sleep(randomInt(50, 200));
    }
  },
  press(keys: string): void {
    native.keyPress(keys);
  },
  scroll(x: number, y: number, dy: number): void {
    native.scroll(x, y, dy);
  },
};
```

- [ ] **Step 4: Manually test in running Electron app**

Open dev console, call `nativeInput.click(x, y)` on a known BrowserView button coordinate. Verify the click registers in the Coupang Wing page.

- [ ] **Step 5: Commit**

```bash
git add src/native/src/input.rs src/native/src/lib.rs src/main/native-input.ts
git commit -m "feat: macOS CGEvent input simulation via napi-rs"
```

---

### Task 6: Host ↔ Agent Integration (the full loop)

**Files:**
- Create: `coupang-pilot/src/main/ipc-handlers.ts`
- Modify: `coupang-pilot/src/main/index.ts` (wire everything together)
- Modify: `coupang-pilot/src/main/agent-bridge.ts` (handle CoreMsg → dispatch actions)

**Interfaces:**
- Consumes: `AgentBridge` (Task 2), `readAXTree` (Task 4), `nativeInput` (Task 5), `WingView` (Task 1)
- Produces:
  - `IpcHandlers`: connects agent-bridge to ax-reader + native-input
  - On `CoreMsg::RequestObservation`: reads AX tree → sends `HostMsg::Observation` back
  - On `CoreMsg::Action`: dispatches to `nativeInput.click/type/press/scroll` based on `ActionKind`
  - On `CoreMsg::ConfirmRequest`: forwards to renderer for seller approval → sends `HostMsg::Confirm`
  - On renderer `chat:send` IPC: sends `HostMsg::Start { task: userText }` to agent

- [ ] **Step 1: Write failing test for action dispatch**

```typescript
// tests/action-dispatch.test.ts
test('click action dispatches to nativeInput with element frame center', async () => {
  const mockInput = { click: vi.fn(), type: vi.fn(), press: vi.fn(), scroll: vi.fn() };
  const elements = [{ id: 'e3', role: 'AXButton', label: 'Save', frame: [100, 200, 80, 30] }];
  const dispatcher = new ActionDispatcher(mockInput, elements);

  await dispatcher.dispatch({ action: 'click', target: 'e3' });

  // Center of frame [100, 200, 80, 30] = (140, 215)
  expect(mockInput.click).toHaveBeenCalledWith(140, 215);
});

test('type action dispatches to nativeInput.type', async () => {
  const mockInput = { click: vi.fn(), type: vi.fn(), press: vi.fn(), scroll: vi.fn() };
  const dispatcher = new ActionDispatcher(mockInput, []);

  await dispatcher.dispatch({ action: 'type', text: '15000' });

  expect(mockInput.type).toHaveBeenCalledWith('15000');
});
```

- [ ] **Step 2: Run test to verify it fails**

Run: `npx vitest run tests/action-dispatch.test.ts`
Expected: FAIL

- [ ] **Step 3: Implement `ActionDispatcher` class in `ipc-handlers.ts`**

`dispatch(action: ActionKind, elements: Element[])`:
- `click`: find element by `target` ID in elements array, compute center from `frame`, call `nativeInput.click(cx, cy)`
- `type`: call `nativeInput.type(text)`
- `key`: call `nativeInput.press(keys)`
- `scroll`: find target element (optional), call `nativeInput.scroll(cx, cy, dy)`
- `open_app`: skip (not applicable in BrowserView-only mode)
- `wait`: `setTimeout(ms)`
- `done` / `ask`: emit to renderer via IPC

- [ ] **Step 4: Wire the full loop in `index.ts`**

On app ready:
1. Create `WingView`, navigate to `seller.coupang.com`
2. Spawn `AgentBridge` with Rust binary path
3. On `agentBridge.on('core-msg')`:
   - `request_observation`: `readAXTree(wingViewPid)` → `agentBridge.send({ type: 'observation', seq, app: 'CoupangWing', ui: elements })`
   - `action`: `dispatcher.dispatch(action)` → `agentBridge.send({ type: 'action_result', id, ok: true })`
   - `confirm_request`: forward to renderer → on response, `agentBridge.send({ type: 'confirm', id, approved })`
   - `finished`: notify renderer "Task complete: {summary}"
4. On renderer `chat:send`: `agentBridge.send({ type: 'start', task: text })`

- [ ] **Step 5: Run tests**

Run: `npx vitest run`
Expected: PASS

- [ ] **Step 6: Manual end-to-end test**

1. `npm run dev`
2. Log in to Coupang Wing in the BrowserView
3. Type "상품관리 페이지로 이동해줘" in chat
4. Observe: agent reads AX tree → Claude API → returns click action → BrowserView navigates

- [ ] **Step 7: Commit**

```bash
git add src/main/ipc-handlers.ts src/main/index.ts src/main/agent-bridge.ts tests/action-dispatch.test.ts
git commit -m "feat: full host-agent loop — AX read → Claude → action dispatch"
```

---

### Task 7: Chat UI (React Renderer)

**Files:**
- Create: `coupang-pilot/src/renderer/Chat.tsx`, `coupang-pilot/src/renderer/MessageBubble.tsx`, `coupang-pilot/src/renderer/styles.css`
- Modify: `coupang-pilot/src/renderer/App.tsx`
- Modify: `coupang-pilot/src/preload/index.ts` (expose chat IPC)
- Test: `coupang-pilot/tests/chat.test.tsx`

**Interfaces:**
- Consumes: IPC channels from Task 6 (`chat:send`, `chat:message`, `chat:confirm`)
- Produces:
  - `<Chat />` component: message list + input box
  - User types → `window.electronAPI.sendChat(text)` → main process
  - Agent messages arrive via `window.electronAPI.onChatMessage(callback)`
  - Confirm dialog: `window.electronAPI.onConfirmRequest(callback)` → shows inline buttons → `window.electronAPI.respondConfirm(id, approved)`

- [ ] **Step 1: Write failing test for Chat component**

```tsx
// tests/chat.test.tsx
import { render, screen, fireEvent } from '@testing-library/react';
import { Chat } from '../src/renderer/Chat';

test('renders input and sends message on Enter', () => {
  const mockSend = vi.fn();
  render(<Chat onSend={mockSend} messages={[]} />);

  const input = screen.getByPlaceholderText('명령을 입력하세요...');
  fireEvent.change(input, { target: { value: '오늘 매출 얼마야?' } });
  fireEvent.keyDown(input, { key: 'Enter' });

  expect(mockSend).toHaveBeenCalledWith('오늘 매출 얼마야?');
});

test('displays user and agent messages', () => {
  const messages = [
    { role: 'user', text: '리뷰 보여줘' },
    { role: 'agent', text: '3개 새 리뷰 있어.' },
  ];
  render(<Chat onSend={vi.fn()} messages={messages} />);

  expect(screen.getByText('리뷰 보여줘')).toBeDefined();
  expect(screen.getByText('3개 새 리뷰 있어.')).toBeDefined();
});
```

- [ ] **Step 2: Run test to verify it fails**

Run: `npx vitest run tests/chat.test.tsx`
Expected: FAIL

- [ ] **Step 3: Implement `Chat.tsx` and `MessageBubble.tsx`**

`Chat`: `messages` state array, input box at bottom. On Enter: call `onSend(text)`, append `{role: 'user', text}`, clear input. `MessageBubble`: user messages right-aligned blue, agent messages left-aligned gray. Confirm requests: inline card with "승인" / "거절" buttons.

Styling: dark theme, monospace for agent messages, Korean-friendly sans-serif (Pretendard or system) for chat.

- [ ] **Step 4: Update `preload/index.ts` with chat IPC**

```typescript
contextBridge.exposeInMainWorld('electronAPI', {
  sendChat: (text: string) => ipcRenderer.send('chat:send', text),
  onChatMessage: (cb: (msg: ChatMessage) => void) => ipcRenderer.on('chat:message', (_, msg) => cb(msg)),
  onConfirmRequest: (cb: (req: ConfirmRequest) => void) => ipcRenderer.on('chat:confirm', (_, req) => cb(req)),
  respondConfirm: (id: string, approved: boolean) => ipcRenderer.send('chat:confirm-response', id, approved),
  onWingStatus: (cb: (s: WingStatus) => void) => ipcRenderer.on('wing:status', (_, s) => cb(s)),
});
```

- [ ] **Step 5: Run tests**

Run: `npx vitest run`
Expected: PASS

- [ ] **Step 6: Manual test**

Type message in chat → see it appear as user bubble → agent processes → agent response appears as gray bubble.

- [ ] **Step 7: Commit**

```bash
git add src/renderer/ src/preload/ tests/chat.test.tsx
git commit -m "feat: chat UI with message bubbles and confirm dialogs"
```

---

### Task 8: Coupang Wing System Prompt

**Files:**
- Modify: `open-skydive/core/crates/skydive-core/src/prompt.rs`
- Create: `coupang-pilot/prompts/coupang-wing-system.md` (source of truth, embedded at build)

**Interfaces:**
- Consumes: `Prompt.system` field (from `llm.rs`)
- Produces: Specialized system prompt that teaches Claude how to navigate Coupang Wing, what the AX tree elements mean, and how to format actions

- [ ] **Step 1: Write the Coupang Wing system prompt**

```markdown
# coupang-pilot/prompts/coupang-wing-system.md

You are CoupangPilot, an AI agent that operates Coupang Wing (seller.coupang.com) on behalf of a Korean e-commerce seller.

## Your Environment
- You see the screen as an accessibility tree: a list of UI elements with IDs (e0, e1, ...), roles (AXButton, AXTextField, AXStaticText, AXLink, AXGroup), labels, and values.
- You control the mouse and keyboard via actions: click, type, key, scroll.
- The seller gives you commands in Korean. Respond concisely in Korean.

## Action Format
Respond with one action per line as JSON:
{"action":"click","target":"e5"}
{"action":"type","text":"15000"}
{"action":"key","keys":"Return"}
{"action":"scroll","dy":-3}
{"action":"done","summary":"가격을 15000원으로 변경했어."}

## Coupang Wing Navigation
- 상품관리: 좌측 메뉴 "상품관리" 클릭
- 주문관리: 좌측 메뉴 "주문/배송" 클릭
- 리뷰관리: 좌측 메뉴 "리뷰관리" 클릭
- 광고센터: 좌측 메뉴 "광고센터" 클릭
- 매출분석: 좌측 메뉴 "매출분석" 클릭
- 정산관리: 좌측 메뉴 "정산관리" 클릭

## Rules
1. ALWAYS use the element ID from the accessibility tree for click targets.
2. After clicking a navigation link, wait for the page to load (use wait action with 2000ms).
3. For price/quantity changes, mark the action as irreversible: {"action":"type","text":"15000","irreversible":true}
4. When asked to collect data, read the accessibility tree values and report them in the done summary.
5. For review replies, ALWAYS show the draft to the seller (use ask action) before typing it.
6. Respond in Korean to the seller.
```

- [ ] **Step 2: Modify `prompt.rs` to load the Coupang prompt**

Add a `coupang_system_prompt()` function that returns the prompt text. For now, embed it as a const string. Later this can be loaded from file.

- [ ] **Step 3: Wire prompt into config**

Add `SKYDIVE_SYSTEM_PROMPT` env var or a `system_prompt_path` config field. Default to the Coupang prompt when running as CoupangPilot.

- [ ] **Step 4: Test that the prompt is included in LLM requests**

Verify by running the agent with `SKYDIVE_LOG_LEVEL=debug` and checking the request body includes the system prompt.

- [ ] **Step 5: Commit**

```bash
git add coupang-pilot/prompts/ open-skydive/core/crates/skydive-core/src/prompt.rs
git commit -m "feat: Coupang Wing specialized system prompt for Claude agent"
```

---

## Verification

After all 8 tasks, the following end-to-end scenario must work:

1. `cd coupang-pilot && npm run dev`
2. Electron opens with split view: left = chat, right = Coupang Wing
3. Seller logs in to Wing manually (first time)
4. Seller types: "상품관리 페이지로 이동해줘"
5. Agent reads AX tree → sends to Claude → receives click action → clicks 상품관리 menu → page navigates
6. Agent confirms: "상품관리 페이지로 이동했어."
7. Quit and reopen → Wing session persists (cookies restored)
