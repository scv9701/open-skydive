# Live mode: continuous perception and one persistent session

Status: design + implementation (protocol v0.3), 2026-12-16. Builds on RESEARCH §3 (what is public
about Skydive) and §8 (next steps). **[C]** = measured or confirmed, **[I]** = inference.

## 1. What Skydive most likely does, and where the PoC falls short

Public facts (RESEARCH §3): continuous screen **video** plus microphone audio instead of
screenshots, work can **start before the user finishes speaking**, the user can interrupt or
correct at any time, **moving the mouse takes back control**, and perception-to-click is 17–26×
faster than screenshot-based computer use. **[C]**

Our reading **[I]**: the speedup cannot come from a faster model alone. It comes from never
paying for the same perception twice. The model holds a running context of the screen. New frames
only add what changed, so a step costs the change plus a few action tokens. There are no per-step
screenshot round trips with a full re-read, and no "task" boundaries that drop the context. The
session is one long stream of events: what the user said, what changed on screen, what the agent
did and what happened.

Measured on the person's vLLM (`qwen4-35b-a3b`, SSH tunnel, `reasoning_effort=none`) **[C]**:

| request | TTFT | cached prompt tokens |
|---|---|---|
| 250-element UI (11.3k tokens), first time | 2,038 ms | 0 |
| same prompt again | 104 ms | 11,333 |
| same prompt + small appended delta | 218 ms | 11,337 |
| one label changed near the start | 1,614 ms | **0** |
| 256×128 image crop | 332 ms total | ~107 tokens |
| 1280×800 full frame | 615 ms total | ~1,035 tokens |

The hybrid linear-attention model only reuses its cache for an **unchanged prefix**. One edit
anywhere throws away everything after it, which in practice here was everything.

Defects in the PoC (v0.2), most costly first:

1. **Every step re-sends the whole UI at the end of a fresh prompt.** The live Chrome runs paid
   ~1.3 s TTFT on every step, all prefill. With an append-only context that step costs ~0.1–0.2 s.
2. **Multi-turn memory breaks the cache every turn.** The latest turn is sent with the full UI.
   Next turn the same message is stored compacted (`<ui>(omitted)</ui>`), so the prompt changes
   from that point on and nothing is reused. Memory is also cut into per-task episodes (16 turns +
   5 summaries) and dropped on Stop. Conversation memory here is chat replay, not a live state.
3. **Perception is pulled, not streamed.** The host only looks when the core asks, so the model
   guesses how long to wait: the live runs spent 1.0–2.5 s per step in model-chosen `wait`s.
   There is no signal for "the page finished loading".
4. **Element ids are positional** (`e1..eN` in walk order). Any change above an element renames
   it, so observations cannot be diffed, every navigation forces a full re-read, and the history
   can't say what an id referred to.
5. **No region of interest.** Screenshots (off by default) are a full-display PNG, ~1k+ tokens
   each, with no notion of where the change happened.
6. **No start-before-finish.** Speech is only sent after 1.2 s of silence; the model and the
   cache sit idle while the user talks.
7. **No user takeover.** The agent keeps clicking while the user moves the mouse.

## 2. Design

```
   mic ──▶ VoiceInput ──utterance{final:false}──┐        ┌──────────── Rust core ───────────────┐
                     └─utterance{final:true}──┐ │        │ Live session (one per process)       │
 SCStream 4 fps ─▶ FrameDiffer ─▶ dirty rects │ │        │  timeline: append-only messages      │
                                  settle      ▼ ▼        │   user: events since last call       │
 AX tree (stable ids) ────────────────▶ observation ───▶ │   assistant: actions it dispatched   │
 InputMonitor (real mouse/keys) ─▶ user_activity ──────▶ │  screen model: id → Element          │
                                                         │  render: full screen or delta+crops  │
 executor ◀──────────────── action / confirm_request ◀── │  states: idle · acting · paused      │
                                                         │  warm-up: prefill while user speaks  │
                                                         └──────────────────────────────────────┘
```

### 2.1 One timeline instead of tasks and chat memory

The core keeps a single **timeline** for the life of the process. It is sent to the LLM as
messages, and only ever appended to:

- `system`: the fixed prompt (byte-stable).
- `user`: the events since the previous call, rendered as tags (below).
- `assistant`: the action lines the core actually dispatched for that call.

Every request is therefore *the previous request + its reply + new events*, which is exactly the
shape the prefix cache rewards. There is no per-task reset: a new utterance is just another
event, and "then open the other one" works because the earlier screens and actions are still
there verbatim.

Event tags in a `user` chunk:

```
<said at="12.4s">뉴스를 눌러줘</said>                      user speech (final)
<screen app="Google Chrome">[elements...]</screen>        full UI (first time, app/window change, or >50% changed)
<changes app="Google Chrome" region="[x,y,w,h]">           diff against the previous screen
  + {"id":"e88","role":"link","label":"정치"}               added
  ~ {"id":"e12","role":"statictext","label":"","value":"3"} changed
  - e40 e41                                                removed
</changes>
<results>s4a1 ok · s4a2 FAILED: unknown target e9</results>
<user_took_over/>                                          the user moved the mouse / typed
<note>…</note>                                             host notes (budget, scrolled-out elements)
```

Images (vision on): crops of the changed regions are attached to the same `user` message.

**Compaction**: when the timeline passes `SKYDIVE_CONTEXT_CHARS` (default 120,000 ≈ 40k
tokens), it is rebuilt as `system` + one `user` message holding a `<memory>` block (the
utterances so far, each with how it ended, as one line each) and a full `<screen>`. That costs one
cold prefill. It is done while idle if possible, and is the only point where the prefix changes.

### 2.2 States, goals and interruptions

- **idle**: nothing to do. Screen changes are tracked (the host keeps a dirty region) but nothing
  is sent to the LLM.
- **acting**: there is an open request. After each call the core re-observes and calls again
  until the model emits `done` or `ask`.
- **paused**: the user took over. The stream is cancelled and nothing is dispatched until the next
  utterance.

The current goal is "the latest `<said>` that has not been finished". A new utterance while
acting cancels the stream, appends `<said>`, and re-plans. That is the interrupt, with no
separate message type. `done`/`ask` emit `finished` and return to idle. Stop on the HUD sends
`user_activity` (pause) instead of killing the agent, so the context survives.

### 2.3 Start before the user finishes (warm-up)

On `utterance{final:false}` (the recognizer heard the first words) the core asks for a fresh
observation, appends it to the timeline, and sends a **warm-up request** (`max_tokens: 1`, same
messages) so the server prefills the new screen while the user is still talking. When the final
utterance arrives, only the `<said>` line is new. Partial text is never shown to the model, because
it may be wrong.

### 2.4 Perception on the host

- **Stable ids**: the AX walker keeps a map `AXUIElement → id` (CF equality) per app. An element
  keeps its id for as long as the app keeps the object; new elements get the next free number.
  The map is dropped when the frontmost app changes.
- **FrameDiffer**: `SCStream` at 4 fps on the display, frames scaled to ~320 px wide; per tile
  (grid 32×20) mean luminance, compared to the previous frame. Changed tiles become rectangles in
  screen points. **Settle** = no changed tile for 250 ms.
- **request_observation `settle: true`**: the host waits until the screen settles (at most
  `max_wait_ms`, default 3000) before reading the AX tree. That replaces model-chosen `wait`s.
  Without Screen Recording permission the host falls back to polling the AX tree until two reads
  match.
- **Regions**: every observation carries the union of dirty rectangles since the previous one.
  With `SKYDIVE_SEND_SCREENSHOT=1` it also carries JPEG crops of those rectangles (largest 3,
  each ≤ 512 px wide) instead of a full-screen PNG.
- **InputMonitor**: a global `NSEvent` monitor for mouse down, scroll, key down and mouse moves of
  more than 8 pt. Events the executor posts are tagged (`eventSourceUserData`) and ignored. Real
  input while acting sends `user_activity`.

## 3. Protocol v0.3 additions

All v0.2 messages stay valid (`start`/`interrupt`/`reset` drive the old per-task loop, used by
the CLI and tests). A core switches to live mode on the first `utterance`.

Host → core:

| type | fields | meaning |
|---|---|---|
| `utterance` | `text: string`, `final: bool` | user speech or typed command. `final:false` = speech started (text may be partial; used for warm-up only) |
| `user_activity` | `kind: "mouse"\|"keyboard"\|"stop"` | real user input or the Stop button: pause |
| `observation` | v0.2 fields + `regions?: [[x,y,w,h]]`, `crops?: [{"rect":[x,y,w,h],"jpeg_b64":string}]`, `settled_ms?: u64` | `regions` = screen area changed since the previous observation; `settled_ms` = how long the host waited for the screen to settle |

Core → host:

| type | fields | meaning |
|---|---|---|
| `request_observation` | `seq: u64`, `settle?: bool`, `max_wait_ms?: u64` | `settle:true`: wait for the screen to settle first |
| `state` | `state: "idle"\|"acting"\|"paused"` | live-mode state changes |

`finished` is still sent when a goal ends (`done`/`ask`/stuck/max steps), so hosts that wait for
it keep working. In live mode element ids are stable across observations as long as the host
keeps them so; the core diffs by id.

Security notes:
- Everything that comes from the screen or the host (element JSON, app names, notes, error
  messages) is escaped before it goes into the timeline (`<`/`>` as `\u003c`/`\u003e` in JSON,
  `‹`/`›` elsewhere), so a page cannot close a tag and forge a `<said>`.
- Action ids are unique for the whole session (`t{call}a{n}`), so a late `confirm` or
  `action_result` for an earlier action can never be taken for a new one. When an interrupt or a
  takeover drops a pending confirmation, the core ignores any later answer to it; the host should
  close its dialog when the state leaves `acting`.

Host implementation notes (mac/, `LiveSession`, `FrameDiffer`, `ScreenWatcher`, `InputMonitor`):
- `regions` is left out when no screen watcher runs (unknown), and `[]` means watched, nothing changed.
- Settling waits at least one frame (250 ms at 4 fps): the change an action causes only shows in
  the next captured frame.
- The watcher excludes the HUD's own windows (its scrolling log would never settle) and the cursor.
- While a confirm dialog is open the host holds later actions and observation requests in order; a
  takeover, a new final utterance, Stop or a non-acting `state` withdraws the dialog unanswered.
- The takeover drop rule only arms while the core acts (or a final utterance was just sent): an idle
  core ignores `user_activity` and sends no `state`, so arming it then would drop the next command.
- `mac/Tests/.../LiveIntegrationTests` runs Swift `LiveSession` against the real Rust core and the
  mock LLM (spoken command, follow-up, takeover, next command); `scripts/e2e.sh` runs it.

Findings from the first real-screen run ("뉴스 눌러줘" on naver.com in Chrome):
- Chromium exposes a page's accessibility tree only after an assistive technology asks; the host
  sets `AXManualAccessibility` (Chrome answers "unsupported" but turns the tree on) and waits for
  an `AXWebArea` the first time. Automation-launched Chrome instances (Playwright) may still show
  only the browser chrome.
- `AXPress` on a web link is not a user gesture: a link that opens a new tab "succeeded" and did
  nothing. Elements inside web content get a real click, only when a hit test at their live center returns the element itself (else AXPress).
- `type` with `\n` posted a newline character instead of Return, so a typed URL was never
  submitted, and the model took the text in the address bar as success. `\n`/`\t` now press
  Return/Tab, and the prompt says typed text is not proof that it took effect.
- With several displays the target is the app with keyboard focus; the screen watcher covers the
  main display only, so changes on other displays report no regions.
- Result after the fixes, one session: "뒤로 가줘" (2 steps) then "뉴스 눌러줘": one click, first
  action 411 ms after the command, TTFT 241 ms on the warm timeline.

## 4. Measured (real `qwen4-35b-a3b`, simulated desktop, 2026-12-16)

`skydive-agent --sim --live` against the person's vLLM, `reasoning_effort=low` **[C]**:

| run | steps | TTFT per step | notes |
|---|---|---|---|
| v0.2, "메모에 '안녕 Skydive' 라고 쓰고 저장해줘" | 2 | 410, 478 ms | chat memory, full UI every step |
| live, same command as the 3rd utterance of a session | 4 | 194, 181, 174, 162 ms | 910/1024 and 1020/1091 prompt tokens cached |
| live, "메모에 '하나' 라고 써줘" → "뒤에 ' 둘' 도 붙이고 저장해줘" → "방금 저장한 메모 지워줘" | 2 + 2 + 2 | first step 514–721 ms, then 241–268 ms | follow-ups resolved from the timeline ("하나 둘", delete via the confirm gate) |

In the simulator the partial and final utterance arrive back to back, so the warm-up is still
running when the real request starts; with real speech (1–2 s) it finishes first. The first live
run also showed the model sending one action per reply; the rule that a text-field click and typing
do not change the screen brought batching back (3 actions in one reply).

Notes:
- The usage line (`prompt N tokens, M cached`) is only logged when the stream ends by itself; a
  stream cut after a screen-changing action never receives the final usage chunk.
- The real model does not know about the simulator's "Browser" app (it is not on screen and there
  is no Dock), so Browser commands end with `ask`. That is a limit of the simulator, not of the mode.
