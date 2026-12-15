//! The pipelined agent loop.
//!
//! Per step: request an observation, start the LLM stream, and dispatch every
//! action **the moment its JSON line is parsed** (while the model keeps
//! streaming). Results are collected concurrently; the next observation is only
//! requested once the stream has ended and every dispatched action reported back.

use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::time::{Duration, Instant};

use futures::StreamExt;

use crate::llm::{LlmClient, LlmEvent, LlmStream, Prompt};
use crate::parser::ActionParser;
use crate::prompt::{user_message, SYSTEM_PROMPT};
use crate::protocol::{Action, ActionKind, CoreMsg, Element, HostMsg, LogLevel};
use crate::safety;

/// Transport to the host. Implemented by the stdio bridge and by [`crate::sim::SimIo`].
///
/// `recv` must be cancel-safe (it is raced against the LLM stream).
/// `None` means the host went away.
pub trait Io {
    fn send(&mut self, msg: CoreMsg) -> impl Future<Output = anyhow::Result<()>> + Send;
    fn recv(&mut self) -> impl Future<Output = Option<HostMsg>> + Send;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RunOutcome {
    Finished {
        ok: bool,
        summary: String,
        steps: u32,
    },
    /// Host sent `shutdown` or closed the channel mid-task.
    Shutdown,
}

enum TurnEnd {
    Continue,
    Done(String),
    Ask(String),
    Declined(String),
    Failed(String),
    Shutdown,
}

pub struct Agent {
    llm: LlmClient,
    /// Max wait for any single host reply (observation / action_result / confirm).
    pub host_timeout: Duration,
    /// Max silence on the LLM stream (including time to first byte).
    pub llm_idle_timeout: Duration,
}

const MAX_HISTORY: usize = 40;

fn ms(since: Instant) -> u64 {
    since.elapsed().as_millis() as u64
}

async fn next_or_pending(s: &mut Option<LlmStream>) -> Option<anyhow::Result<LlmEvent>> {
    match s {
        Some(s) => s.next().await,
        None => std::future::pending().await,
    }
}

impl Agent {
    pub fn new(llm: LlmClient) -> Self {
        Agent {
            llm,
            host_timeout: Duration::from_secs(120),
            llm_idle_timeout: Duration::from_secs(180),
        }
    }

    pub fn llm(&self) -> &LlmClient {
        &self.llm
    }

    /// Run one task to completion. Errors are transport (Io) failures only;
    /// LLM failures are reported to the host as `error` + `finished{ok:false}`.
    pub async fn run_task<I: Io>(&self, io: &mut I, task: &str) -> anyhow::Result<RunOutcome> {
        let max_steps = self.llm.config().max_steps;
        let mut task = task.trim().to_string();
        let mut history: Vec<String> = Vec::new();
        let mut seq = 0u64;
        let mut step = 0u32;
        io.send(CoreMsg::log(LogLevel::Info, format!("task: {task}")))
            .await?;

        loop {
            if step >= max_steps {
                return finish(
                    io,
                    false,
                    format!("gave up after {max_steps} steps without done"),
                    step,
                )
                .await;
            }
            step += 1;
            seq += 1;
            io.send(CoreMsg::RequestObservation { seq }).await?;

            // Wait for the matching observation (interrupts are still accepted).
            let (app, ui, shot, note) = loop {
                match tokio::time::timeout(self.host_timeout, io.recv()).await {
                    Err(_) => {
                        io.send(CoreMsg::Error {
                            message: "timed out waiting for observation".into(),
                        })
                        .await?;
                        return finish(io, false, "host did not send an observation".into(), step)
                            .await;
                    }
                    Ok(None) | Ok(Some(HostMsg::Shutdown)) => return Ok(RunOutcome::Shutdown),
                    Ok(Some(HostMsg::Observation {
                        seq: s,
                        app,
                        ui,
                        screenshot_png_b64,
                        note,
                    })) if s == seq => break (app, ui, screenshot_png_b64, note),
                    Ok(Some(HostMsg::Interrupt { text })) => {
                        apply_interrupt(&mut task, &mut history, &text)
                    }
                    Ok(Some(other)) => {
                        io.send(CoreMsg::log(
                            LogLevel::Debug,
                            format!("ignored while observing: {other:?}"),
                        ))
                        .await?
                    }
                }
            };

            let prompt = Prompt {
                system: SYSTEM_PROMPT.to_string(),
                user: user_message(&task, &app, &ui, &history, note.as_deref()),
                screenshot_png_b64: shot,
            };
            let end = self
                .run_turn(io, step, prompt, &ui, &mut task, &mut history)
                .await?;
            if history.len() > MAX_HISTORY {
                history.drain(..history.len() - MAX_HISTORY);
            }
            match end {
                TurnEnd::Continue => {}
                TurnEnd::Done(s) => return finish(io, true, s, step).await,
                TurnEnd::Ask(q) => {
                    return finish(io, false, format!("needs input: {q}"), step).await
                }
                TurnEnd::Declined(what) => {
                    return finish(io, false, format!("user declined: {what}"), step).await
                }
                TurnEnd::Failed(e) => {
                    io.send(CoreMsg::Error { message: e.clone() }).await?;
                    return finish(io, false, e, step).await;
                }
                TurnEnd::Shutdown => return Ok(RunOutcome::Shutdown),
            }
        }
    }

    async fn run_turn<I: Io>(
        &self,
        io: &mut I,
        step: u32,
        prompt: Prompt,
        ui: &[Element],
        task: &mut String,
        history: &mut Vec<String>,
    ) -> anyhow::Result<TurnEnd> {
        let mut t = Turn {
            step,
            ui,
            t0: Instant::now(),
            stream: Some(self.llm.stream_lazy(prompt)),
            parser: ActionParser::new(),
            n: 0,
            emitted: 0,
            ttft: None,
            first_action: None,
            total: None,
            reasoning_chars: 0,
            text: String::new(),
            in_flight: HashMap::new(),
            awaiting_confirm: None,
            queue: VecDeque::new(),
            terminal: None,
            any_failed: false,
            declined: None,
            interrupted: false,
            llm_error: None,
            metrics_sent: false,
        };

        enum Ev {
            Host(Option<HostMsg>),
            Llm(Option<anyhow::Result<LlmEvent>>),
            Timeout,
        }

        loop {
            if t.stream.is_none() {
                if !t.metrics_sent {
                    t.metrics_sent = true;
                    let total = t.total.unwrap_or_else(|| ms(t.t0));
                    io.send(CoreMsg::Metrics {
                        step,
                        ttft_ms: t.ttft.unwrap_or(total),
                        first_action_ms: t.first_action,
                        total_ms: total,
                        actions: t.emitted,
                    })
                    .await?;
                    let snippet: String = t.text.chars().take(600).collect();
                    io.send(CoreMsg::log(
                        LogLevel::Debug,
                        format!(
                            "step {step}: {} text chars, {} reasoning chars, {} skipped objects; text: {snippet}",
                            t.text.chars().count(),
                            t.reasoning_chars,
                            t.parser.skipped
                        ),
                    ))
                    .await?;
                }
                if t.in_flight.is_empty() && t.awaiting_confirm.is_none() && t.queue.is_empty() {
                    break;
                }
            }
            let idle = if t.stream.is_some() {
                self.llm_idle_timeout
            } else {
                self.host_timeout
            };
            let ev = tokio::select! {
                biased;
                m = io.recv() => Ev::Host(m),
                e = next_or_pending(&mut t.stream) => Ev::Llm(e),
                _ = tokio::time::sleep(idle) => Ev::Timeout,
            };
            match ev {
                Ev::Timeout => {
                    if t.stream.is_some() {
                        t.cancel_stream();
                        t.llm_error = Some("LLM stream stalled (idle timeout)".into());
                    } else {
                        return Ok(TurnEnd::Failed("timed out waiting for host reply".into()));
                    }
                }
                Ev::Llm(None) => {
                    t.parser.finish();
                    t.cancel_stream();
                }
                Ev::Llm(Some(Err(e))) => {
                    t.cancel_stream();
                    t.llm_error = Some(format!("LLM error: {e:#}"));
                }
                Ev::Llm(Some(Ok(LlmEvent::Reasoning(r)))) => {
                    t.ttft.get_or_insert_with(|| ms(t.t0));
                    t.reasoning_chars += r.chars().count();
                }
                Ev::Llm(Some(Ok(LlmEvent::Text(s)))) => {
                    t.ttft.get_or_insert_with(|| ms(t.t0));
                    t.text.push_str(&s);
                    for a in t.parser.feed(&s) {
                        t.on_parsed(io, a).await?;
                    }
                }
                Ev::Host(None) | Ev::Host(Some(HostMsg::Shutdown)) => return Ok(TurnEnd::Shutdown),
                Ev::Host(Some(HostMsg::ActionResult { id, ok, error })) => {
                    if let Some(a) = t.in_flight.remove(&id) {
                        let line = if ok {
                            format!("{} -> ok", a.to_json())
                        } else {
                            t.any_failed = true;
                            format!("{} -> FAILED: {}", a.to_json(), error.unwrap_or_default())
                        };
                        history.push(line);
                    }
                }
                Ev::Host(Some(HostMsg::Confirm { id, approved })) => {
                    if t.awaiting_confirm
                        .as_ref()
                        .is_some_and(|(cid, _)| *cid == id)
                    {
                        let (id, a) = t.awaiting_confirm.take().expect("checked");
                        if approved {
                            history.push(format!("(user approved {})", a.to_json()));
                            t.dispatch(io, id, a, true).await?;
                            t.flush_queue(io).await?;
                        } else {
                            history.push(format!("(user declined {})", a.to_json()));
                            t.declined = Some(a.to_json());
                            t.queue.clear();
                            t.cancel_stream();
                        }
                    }
                }
                Ev::Host(Some(HostMsg::Interrupt { text })) => {
                    t.cancel_stream();
                    t.queue.clear();
                    t.terminal = None;
                    if let Some((_, a)) = t.awaiting_confirm.take() {
                        history.push(format!("(not executed, superseded: {})", a.to_json()));
                    }
                    t.interrupted = true;
                    apply_interrupt(task, history, &text);
                    io.send(CoreMsg::log(LogLevel::Info, format!("interrupted: {text}")))
                        .await?;
                }
                Ev::Host(Some(other)) => {
                    io.send(CoreMsg::log(
                        LogLevel::Debug,
                        format!("ignored mid-turn: {other:?}"),
                    ))
                    .await?;
                }
            }
        }

        if let Some(e) = t.llm_error {
            return Ok(TurnEnd::Failed(e));
        }
        if let Some(d) = t.declined {
            return Ok(TurnEnd::Declined(d));
        }
        if t.interrupted {
            return Ok(TurnEnd::Continue);
        }
        if let Some(term) = t.terminal {
            if t.any_failed {
                history.push(
                    "(terminal action ignored because an action in the same turn failed)".into(),
                );
                return Ok(TurnEnd::Continue);
            }
            return Ok(match term.kind {
                ActionKind::Done { summary } => TurnEnd::Done(summary),
                ActionKind::Ask { question } => TurnEnd::Ask(question),
                _ => TurnEnd::Continue,
            });
        }
        if t.emitted == 0 {
            history.push("(previous response contained no valid action lines)".into());
        }
        Ok(TurnEnd::Continue)
    }
}

struct Turn<'a> {
    step: u32,
    ui: &'a [Element],
    t0: Instant,
    stream: Option<LlmStream>,
    parser: ActionParser,
    /// Actions parsed (non-terminal); used for ids.
    n: u32,
    /// `action` + `confirm_request` messages emitted.
    emitted: u32,
    ttft: Option<u64>,
    first_action: Option<u64>,
    total: Option<u64>,
    reasoning_chars: usize,
    text: String,
    in_flight: HashMap<String, Action>,
    awaiting_confirm: Option<(String, Action)>,
    /// Parsed actions held back behind a pending confirm (order is preserved).
    queue: VecDeque<(String, Action)>,
    terminal: Option<Action>,
    any_failed: bool,
    declined: Option<String>,
    interrupted: bool,
    llm_error: Option<String>,
    metrics_sent: bool,
}

impl Turn<'_> {
    fn cancel_stream(&mut self) {
        if self.stream.take().is_some() {
            self.total = Some(ms(self.t0));
        }
    }

    async fn on_parsed<I: Io>(&mut self, io: &mut I, a: Action) -> anyhow::Result<()> {
        if self.terminal.is_some() || self.declined.is_some() || self.stream.is_none() {
            return Ok(());
        }
        if a.is_terminal() {
            // Nothing after done/ask matters: stop generating now.
            self.terminal = Some(a);
            self.cancel_stream();
            return Ok(());
        }
        self.n += 1;
        let id = format!("s{}a{}", self.step, self.n);
        if self.awaiting_confirm.is_some() || !self.queue.is_empty() {
            self.queue.push_back((id, a));
            return Ok(());
        }
        self.submit(io, id, a).await
    }

    async fn submit<I: Io>(&mut self, io: &mut I, id: String, a: Action) -> anyhow::Result<()> {
        if let Some(reason) = safety::check(&a, self.ui) {
            self.first_action.get_or_insert_with(|| ms(self.t0));
            self.emitted += 1;
            io.send(CoreMsg::ConfirmRequest {
                id: id.clone(),
                action: a.clone(),
                reason,
            })
            .await?;
            self.awaiting_confirm = Some((id, a));
            Ok(())
        } else {
            self.dispatch(io, id, a, false).await
        }
    }

    /// `counted`: already counted as emitted (its `confirm_request` was).
    async fn dispatch<I: Io>(
        &mut self,
        io: &mut I,
        id: String,
        a: Action,
        counted: bool,
    ) -> anyhow::Result<()> {
        if !counted {
            self.first_action.get_or_insert_with(|| ms(self.t0));
            self.emitted += 1;
        }
        io.send(CoreMsg::Action {
            id: id.clone(),
            step: self.step,
            action: a.clone(),
        })
        .await?;
        self.in_flight.insert(id, a);
        Ok(())
    }

    async fn flush_queue<I: Io>(&mut self, io: &mut I) -> anyhow::Result<()> {
        while self.awaiting_confirm.is_none() {
            let Some((id, a)) = self.queue.pop_front() else {
                break;
            };
            self.submit(io, id, a).await?;
        }
        Ok(())
    }
}

fn apply_interrupt(task: &mut String, history: &mut Vec<String>, text: &str) {
    task.push_str("\nUser correction: ");
    task.push_str(text.trim());
    history.push(format!("(user interrupted: {})", text.trim()));
}

async fn finish<I: Io>(
    io: &mut I,
    ok: bool,
    summary: String,
    steps: u32,
) -> anyhow::Result<RunOutcome> {
    io.send(CoreMsg::Finished {
        summary: summary.clone(),
        steps,
        ok,
    })
    .await?;
    Ok(RunOutcome::Finished { ok, summary, steps })
}
