# open-skydive — research notes

Date: 2026-12-15. Legend: **[C]** = confirmed from the cited source, **[I]** = our inference / general knowledge, not verified against a primary source.

## 0. Skill discovery (open skills ecosystem)

- `npx -y skills find <query>` (the `skills` CLI from npm, vercel-labs) installs and runs fine from registry.npmjs.org, but every search returned "No skills found": the CLI queries `skills.sh`, which the session proxy blocks (HTTP 403). **[C]**
- Via web search instead, the relevant skills that exist on skills.sh / tessl:
  - `find-skills` (vercel-labs/skills): a meta-skill that tells an agent to run `npx skills find` / `npx skills add`, prefer skills with 1K+ installs and reputable sources. [skills.sh](https://www.skills.sh/vercel-labs/skills/find-skills) **[C]**
  - `macos-computer-use` (robinebers/skills): screenshot + mouse/keyboard control; only permission troubleshooting is useful to us ("check Accessibility / Screen & System Audio Recording for the *host app* running the agent — not necessarily Terminal"). 1 install, three security audits rated "Warn". [skills.sh](https://skills.sh/robinebers/skills/macos-computer-use) **[C]**
  - `macos-accessibility` (martinholovsky/claude-skills-generator): useful checklist — check TCC first, block sensitive apps (Keychain Access, System Settings, SecurityAgent, Terminal, password managers), batch reads with `AXUIElementCopyMultipleAttributeValues`, limit depth, cache elements with a short TTL, debounce AXObserver callbacks. [tessl](https://tessl.io/registry/skills/github/martinholovsky/claude-skills-generator/macos-accessibility) **[C]**
  - Others found but not inspected: NousResearch hermes-agent `macos-computer-use`, agent-zero `host-computer-use-macos`, deepchat `cua-driver`.
- Verdict: nothing worth installing; we borrowed the AX performance and blocklist ideas (see §4, §7). Nothing was installed.

## 1. Model: `qwen4-35b-a3b` (Hugging Face card)

Source: [Qwen/Qwen4-35B-A3B model card](https://huggingface.co/Qwen/Qwen4-35B-A3B) (updated 2026-12-08), [vLLM recipe](https://recipes.vllm.ai/Qwen/Qwen4-35B-A3B).

- The model name matches exactly: Qwen Cloud serves it as `qwen4-35b-a3b`. **[C]**
- **It can take images and video:** "Causal Language Model with Vision Encoder", pipeline `image-text-to-text`, and the card shows `image_url` and `video_url` content parts in Chat Completions. **[C]** → `SKYDIVE_SEND_SCREENSHOT=1` should work *if* the person's vLLM was not started text-only (the recipe has a "Text only" mode that skips the vision encoder). **[C/I]** Confirm with one test request before relying on it.
- Architecture: 35B total / 3B active MoE (256 experts, 8+1 active), hybrid Gated DeltaNet + sparse attention, MTP head (3 speculative tokens in the recipe), **native context 1,048,576 tokens**. **[C]**
- Tool calling: the recipe serves with `--enable-auto-tool-choice --tool-call-parser qwen4 --reasoning-parser qwen4`. **[C]**
- Thinking control (card): `reasoning_effort` ∈ `xhigh | high (default) | low | off`, passed via `chat_template_kwargs`; `enable_thinking=False` ≡ `off`. **[C]** The vLLM recipe says that for vLLM's top-level `reasoning_effort` the values are `xhigh | high | low | none`, and to **use `none`, not `off`**. **[C]** There is **no `medium`** level. **[C]** The person reports the server default is `xhigh` rather than the card's `high`. That probably comes from `--default-chat-template-kwargs`. **[I]**
- The card warns that low effort can raise *total* task time through more failures and retries. **[C]**
- Recommended sampling **[C]**:
  - thinking: `temperature=1.0, top_p=0.95, top_k=20, min_p=0, presence_penalty=0`
  - non-thinking (our default with `none`/`low`): `temperature=0.7, top_p=0.8, top_k=20, min_p=0, presence_penalty=1.5`
- Video input in vLLM: `mm_processor_kwargs: {"fps": 2, "do_sample_frames": true}` (needs `--media-io-kwargs '{"video":{"num_frames":-1}}'`). **[C]** That opens a path toward Skydive-style "screen video" input (§8).

## 2. vLLM server specifics

| topic | finding | source |
|---|---|---|
| reasoning field | **Current vLLM returns reasoning as `reasoning`** in both streaming `delta` and the non-streaming `message`. It **was previously `reasoning_content`**, and clients that read only the old name silently get empty reasoning. The Qwen4 card's own sample reads **both** (`delta.reasoning_content`, else `delta.reasoning`). **[C]** → parse both, prefer `reasoning`. | [vLLM reasoning outputs](https://docs.vllm.ai/en/v0.32.0/features/reasoning_outputs/), model card |
| `reasoning_effort` | `low/medium/high` turn thinking on and `none` turns it off. If it is omitted, vLLM injects nothing and the chat-template default applies. An explicit `chat_template_kwargs.enable_thinking` overrides it. `--default-chat-template-kwargs` sets server defaults. **[C]** | same |
| `vllm_xargs` | Sent as `extra_body={"vllm_xargs": {...}}`. It passes custom arguments to custom logits processors, which should implement `validate_params`. The docs example uses an int. **[C]** `allow_han` is therefore a custom logits processor on the person's server that suppresses Han tokens. **[I]** Keep it off by default and set it only when the task or UI needs CJK ideographs (Japanese/Chinese text, some Korean hanja). | [vLLM custom arguments](https://docs.vllm.ai/en/latest/features/custom_arguments/) |
| structured outputs | `extra_body={"structured_outputs": {"json"|"regex"|"choice"|"grammar"|"structural_tag": ...}}` or `response_format: {"type":"json_schema",...}`. The old `guided_json` etc. were **removed in v0.12**. For reasoning models, the constraint starts after the reasoning-end token, and `--structured-outputs-config.enable_in_reasoning` exists. **[C]** | [vLLM structured outputs](https://docs.vllm.ai/en/latest/features/structured_outputs.html) |
| Anthropic API | vLLM has an Anthropic-compatible Messages handler (`create_messages`, `count_tokens`). It supports base64 and URL images, converts `tool_use` to OpenAI function calls, has extended-thinking config, and uses `disabled_thinking_effort='none'`. **[C]** The path is `/v1/messages`. **[I, matches the person's report]** | [vLLM anthropic serving](https://docs.vllm.ai/en/stable/api/vllm/entrypoints/anthropic/serving/) |
| TTFT | Measure client-side as the time from request send to the first SSE chunk with non-empty `content` **or** `reasoning`. Report both "first token" and "first content token", because reasoning delays the first action. Use `stream_options: {"include_usage": true}` for token counts. **[C: card example uses include_usage]** vLLM also exposes Prometheus `/metrics` with a TTFT histogram. **[I]** | |
| speed | Recipe: MTP speculative decoding (`num_speculative_tokens: 3`), prefix caching on. **[C]** Prefix caching rewards a **stable prompt prefix**: put the system prompt and tool schema first and the volatile UI tree last. **[I]** | recipe |

## 3. What is public about OpenAI Skydive (2026-12-15)

Sources: [Decrypt](https://decrypt.co/385095/openai-skydive-chatgpt-control-your-computer-real-time), [The National](https://www.thenationalnews.com/future/technology/2026/12/15/openai-launches-skydive-as-fastest-way-for-ai-to-operate-a-computer/).

- **[C]** It replaces screenshot-based computer use with **continuous screen video plus microphone audio**. Users speak or type, and it can **start before the user finishes describing the task**.
- **[C]** Speed: perception-to-click time is **17× faster** (default) and **26× faster** ("Fastest" tier, Pro $500) than the same model in existing ChatGPT computer use. On OSWorld 2.1 it takes **about 2 min per task versus 11 min**, with comparable accuracy. Decrypt names the model **GPT-6.1 Terra**. The National only says "GPT-6 family" and uses GPT-6.1 Terra as the accuracy baseline.
- **[C]** Interaction: the user can interrupt, correct, or change instructions mid-task, and **moving the mouse takes back control**. It can draw overlays and annotations on screen.
- **[C]** Safety: real-time safeguards check what it is *about to say or do* and can block the response or stop the action before it happens. It pauses for review before sensitive actions. Screen and audio are not retained, but transcripts and records of flagged actions may be.
- **[C]** Availability: macOS ChatGPT app only (Windows in progress), Pro outside the EEA/UK/CH, and Business Premium.
- **[I]** OpenAI has published no architecture. The speedup plausibly comes from (a) streaming perception, with no screenshot round trip per step, (b) emitting and executing actions incrementally, and (c) fewer, cheaper reasoning tokens per action.
- The public [computer-use API guide](https://developers.openai.com/api/docs/guides/tools-computer-use.md) is still the batch loop. It defines a `computer_call` with an ordered `actions[]` list (click, double_click, drag, move, scroll, keypress, type, wait, screenshot), executes them in order, and returns a screenshot as `computer_call_output`. It advises `detail: "original"` screenshots, rescaling coordinates when downscaling, confirming consequential actions, treating screen content as untrusted, and bounding steps, time, and cost. **[C]** Our `action` lines match its batched-actions idea, but we stream them.

## 4. How low-latency computer-use agents are built

- **Where time goes:** OSWorld-Human measured that LLM planning and reflection take **75–94 % of task latency**. Screenshot and action execution take 1–4 %. Later steps are up to 3× slower because history grows the prompt (prefill). Agents take 1.4–2.7× more steps than needed, and **grouping actions per observation** cut steps sharply (e.g. Calc 13.6 → 5.9). A11y-tree generation took 3–26 s in their Linux setup and added thousands of tokens. Set-of-Marks was cheap and reduced steps. **[C]** [arXiv 2506.16042](https://arxiv.org/html/2506.16042v1)
  → **[I]** Main levers: fewer and shorter LLM calls, several actions per call, a bounded history, a compact UI representation, and a prefix-cache-friendly prompt.
- **Decode off the critical path:** "Why are GUI agents correct but late?" pre-compiles a small policy tree of guards and pre-authorized actions during idle time. At event time a lightweight router fires a branch with no new generation. Results on **Qwen3.6-35B-A3B**: success 0.78 vs 0.34 reactive, with a reactive round trip of about 567 ms p50. It costs about 3.2× tokens and helps only when actions can be enumerated in advance. **[C]** [alphaXiv 2607.28399](https://www.alphaxiv.org/abs/2607.28399) → this is a concrete "speculative execution" design for later (§8).
- **Observation choice [I + sources]:** an AX tree (text, small, ids that map directly to `AXPress`) is fast and exact for native Cocoa apps. Screenshots or video are needed for canvas, WebGL, games, and poorly labelled Electron apps. Set-of-Mark (numbered boxes drawn on the screenshot over AX elements) combines both. The PoC uses the AX tree with optional screenshot.
- **Executor on macOS:**
  - Element-indexed **AX actions** (`AXPress` etc.) need no coordinates and work on occluded windows. Pixel clicks are the fallback for canvas/WebGL. **[C]** [cua.ai blog](https://cua.ai/blog/inside-macos-window-internals)
  - `CGEventPost` goes into the global HID stream and moves the user's cursor. `CGEvent.postToPid` does not move the cursor, but Chrome's renderer drops those synthetic clicks. Keyboard via `postToPid` is fine. Canvas apps only accept HID-tap events. **[C]** (same source; their workarounds use private SkyLight APIs, which we avoid)
  - axcli uses the same layering: AXPress → `CGEventPostToPid` → global CGEvent with activate. **[C]** [axcli README](https://raw.githubusercontent.com/andelf/axcli/HEAD/README.md)
- **AX tree walking performance:** each attribute fetch is an IPC call (about 0.05 ms server-side in WebKit's measurements; caching gave 10–20×). **[C]** [WebKit AX perf](https://trac.webkit.org/wiki/WebKitAccessibilityPerformance) **[I/skill]** Batch with `AXUIElementCopyMultipleAttributeValues`, set `AXUIElementSetMessagingTimeout` (e.g. 0.25 s) so a hung app can't stall the host, cap depth (about 25) and node count (about 300), skip invisible or zero-size nodes, and walk only the frontmost app's focused window. Chromium/Electron expose the full web AX tree only after `AXEnhancedUserInterface` / `AXManualAccessibility` is set on the app element.

## 5. macOS capture APIs

- `SCStream` (ScreenCaptureKit, macOS 12.3+) gives continuous frames with `minimumFrameInterval` and `queueDepth`. **[I: version from memory]** `SCScreenshotManager` (macOS **14.0+**) gives single frames via `captureImage(contentFilter:configuration:)` and `captureSampleBuffer`. Newer `captureScreenshot(...SCScreenshotConfiguration)` / `captureImage(in: CGRect)` variants exist. **[C]** [Apple docs](https://developer.apple.com/documentation/screencapturekit/scscreenshotmanager.md) The newer variants are probably macOS 26. **[I]**
- For the PoC, one `SCScreenshotManager.captureImage` per observation is enough (target macOS 14+). For "Skydive-like" mode, run an `SCStream` at 2–5 fps, keep only the latest frame (`queueDepth` small), downscale to about 1280 px wide, and send a frame only when it changed. **[I]**

## 6. TCC permissions: CLI vs app bundle

- **[C]** On macOS 26.1, plain, non-bundled executables can get Screen Recording but **do not appear in System Settings** (Apple DTS: a bug). When launched from Terminal or VS Code, the *parent app* is listed. A `.app` bundle shows up correctly. [Apple forum 807898](https://developer.apple.com/forums/thread/807898)
- **[C]** TCC attributes a child to its **responsible process** (the parent app), and DTS showed a child using its parent's grant. Caveats: the chain can break, and one report has a Swift app → Python child failing. [Apple forum 805245](https://developer.apple.com/forums/thread/805245) An embedded Info.plist with a stable bundle ID matters for Accessibility of CLI tools. Debug with `log stream --predicate 'process beginswith "tcc"'`. [Apple forum 750905](https://developer.apple.com/forums/thread/750905)
- **For open-skydive [I]:** the Swift host (not the Rust core) does all AX, CGEvent, and capture calls, so only the host needs Accessibility and Screen Recording. During development, the host running from Terminal inherits Terminal's grants, which is easy but over-broad. For real use, ship the host as a signed `.app` with a fixed bundle ID, and check with `AXIsProcessTrustedWithOptions` / `CGPreflightScreenCaptureAccess` at startup. Note that macOS 15+ periodically re-asks the user to confirm Screen Recording for apps not using the system picker. **[I, from memory]**

## 7. What this means for open-skydive (changes to make)

1. **Read reasoning from `delta.reasoning` and fall back to `delta.reasoning_content`.** Don't count reasoning chunks as actions, but do count them for "first token". Log `ttft_ms` (first any-token) and `first_action_ms` separately.
2. **Effort values:** valid values are `none`, `low`, `high`, `xhigh`. There is **no `medium`**, and `off` belongs to `chat_template_kwargs` only. Keep default `low`, and offer `none` for minimum latency. Send top-level `reasoning_effort`, which vLLM maps through the template.
3. **Sampling:** with `none`/`low`, send `temperature 0.7, top_p 0.8, top_k 20, presence_penalty 1.5`. `top_k` goes as a vLLM extra field in the body.
4. **Vision is available.** `SKYDIVE_SEND_SCREENSHOT=1` with an `image_url` data-URI part is valid for this model. Probe once at startup and fall back to text if the server rejects images.
5. **Prompt layout for prefix caching:** keep the system prompt and action grammar byte-stable first, put the volatile `<ui>` last, and keep `<history>` bounded (last N lines).
6. **Structured outputs:** they could constrain each line to the Action schema. Caveats: it applies after reasoning ends, and a single `json_schema` constrains the whole response, not NDJSON lines. Use a `regex` or `grammar` for "one or more JSON lines" later. The PoC keeps a tolerant line parser.
7. **`allow_han`:** leave it off. Turn it on automatically if the UI tree contains Han characters the model must type.
8. **Executor priority** in the Swift host: `AXPress` / `AXSetValue` first, then CGEvent click at the frame center (global, with activate), plus AX messaging timeout and node caps.

## 8. Prioritized next steps beyond the PoC

1. **Measure:** a TTFT and first-action benchmark script against the real endpoint, at `none` vs `low` vs `high`, text-only vs with a screenshot.
2. **Structured outputs:** a grammar for NDJSON Action lines, which cuts parse failures to zero.
3. **Frame streaming:** an `SCStream` at 2–5 fps with a change detector. Send the latest frame and an AX diff instead of full re-observations, and try the model's `video_url` input.
4. **Set-of-Mark overlay:** draw element ids on the screenshot for apps whose AX tree is poor.
5. **Voice input:** mic → local streaming ASR (e.g. a Whisper-family model) → `start`/`interrupt` messages. Allow "barge-in" to cancel the LLM stream as soon as speech starts.
6. **User takeover:** a CGEventTap or `NSEvent` global monitor on mouse movement that pauses the agent immediately (like Skydive), and resumes on command.
7. **Safety classifier:** a second, cheap model call (or the same model with `none` effort) that scores each action plus its target before dispatch, in parallel with the stream. Add an app blocklist (Keychain Access, System Settings, password managers, Terminal) and allowlist mode.
8. **Speculative / pre-compiled actions:** during idle time, have the model emit guarded "if X appears, do Y" branches (the AAPT idea), and execute them locally on screen-change events.
9. **Background input:** `postToPid` for keyboard, and look at non-private ways to avoid stealing focus.
10. **Signed `.app` packaging** for stable TCC grants. Store the API key only in the Keychain.
