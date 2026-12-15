//! Streaming LLM client for OpenAI-compatible `/chat/completions` and
//! Anthropic-compatible `/messages` endpoints (SSE).

use std::collections::VecDeque;
use std::pin::Pin;

use anyhow::{anyhow, bail, Context};
use futures::{Stream, StreamExt};
use serde_json::{json, Value};

use crate::config::{ApiMode, Config};

/// One streamed event, normalized across APIs.
#[derive(Debug, Clone, PartialEq)]
pub enum LlmEvent {
    /// Visible answer text (what the action parser consumes).
    Text(String),
    /// Reasoning / thinking text (counted, never parsed for actions).
    Reasoning(String),
}

pub type LlmStream = Pin<Box<dyn Stream<Item = anyhow::Result<LlmEvent>> + Send>>;

/// A single-turn prompt: system text + one user message (+ optional screenshot).
#[derive(Debug, Clone, Default)]
pub struct Prompt {
    pub system: String,
    pub user: String,
    pub screenshot_png_b64: Option<String>,
    /// Earlier turns `(user, assistant)`, oldest first, sent before `user` (multi-turn memory).
    pub history: Vec<(String, String)>,
}

fn history_messages(p: &Prompt) -> Vec<Value> {
    let mut v = Vec::new();
    for (u, a) in &p.history {
        v.push(json!({"role": "user", "content": u}));
        let a = if a.trim().is_empty() {
            "(no actions)"
        } else {
            a.as_str()
        };
        v.push(json!({"role": "assistant", "content": a}));
    }
    v
}

#[derive(Clone)]
pub struct LlmClient {
    http: reqwest::Client,
    cfg: Config,
}

fn is_loopback(url: &str) -> bool {
    let rest = url.split("://").nth(1).unwrap_or(url);
    let host = rest.split('/').next().unwrap_or("");
    host.starts_with("127.") || host.starts_with("localhost") || host.starts_with("[::1]")
}

impl LlmClient {
    pub fn new(cfg: Config) -> anyhow::Result<Self> {
        let mut b = reqwest::Client::builder()
            .connect_timeout(std::time::Duration::from_secs(10))
            .user_agent(concat!("open-skydive/", env!("CARGO_PKG_VERSION")));
        if is_loopback(&cfg.base_url) {
            b = b.no_proxy();
        }
        Ok(LlmClient {
            http: b.build()?,
            cfg,
        })
    }

    pub fn config(&self) -> &Config {
        &self.cfg
    }

    /// Build the JSON request body (exposed for tests).
    pub fn request_body(&self, p: &Prompt) -> Value {
        let c = &self.cfg;
        match c.api {
            ApiMode::OpenAi => {
                let user_content = match (&p.screenshot_png_b64, c.send_screenshot) {
                    (Some(img), true) => json!([
                        {"type": "text", "text": p.user},
                        {"type": "image_url", "image_url": {"url": format!("data:image/png;base64,{img}")}}
                    ]),
                    _ => json!(p.user),
                };
                let mut messages = vec![json!({"role": "system", "content": p.system})];
                messages.extend(history_messages(p));
                messages.push(json!({"role": "user", "content": user_content}));
                let mut body = json!({
                    "model": c.model,
                    "messages": messages,
                    "stream": true,
                    "max_tokens": c.max_tokens,
                    "temperature": 0,
                });
                if !c.reasoning_effort.is_empty() {
                    body["reasoning_effort"] = json!(c.reasoning_effort);
                }
                if c.allow_han {
                    body["vllm_xargs"] = json!({"allow_han": true});
                }
                body
            }
            ApiMode::Anthropic => {
                let user_content = match (&p.screenshot_png_b64, c.send_screenshot) {
                    (Some(img), true) => json!([
                        {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": img}},
                        {"type": "text", "text": p.user}
                    ]),
                    _ => json!(p.user),
                };
                let mut messages = history_messages(p);
                messages.push(json!({"role": "user", "content": user_content}));
                let mut body = json!({
                    "model": c.model,
                    "system": p.system,
                    "messages": messages,
                    "stream": true,
                    "max_tokens": c.max_tokens,
                    "temperature": 0,
                });
                if c.allow_han {
                    body["vllm_xargs"] = json!({"allow_han": true});
                }
                body
            }
        }
    }

    /// Like [`LlmClient::stream`], but connecting happens on first poll, so the
    /// whole request (including time to headers) can be raced and cancelled.
    pub fn stream_lazy(&self, p: Prompt) -> LlmStream {
        let me = self.clone();
        Box::pin(
            futures::stream::once(async move {
                match me.stream(&p).await {
                    Ok(s) => s,
                    Err(e) => Box::pin(futures::stream::once(async move { Err(e) })) as LlmStream,
                }
            })
            .flatten(),
        )
    }

    /// Start a streaming completion. Resolves once response headers arrive.
    pub async fn stream(&self, p: &Prompt) -> anyhow::Result<LlmStream> {
        let c = &self.cfg;
        let path = match c.api {
            ApiMode::OpenAi => "/chat/completions",
            ApiMode::Anthropic => "/messages",
        };
        let url = format!("{}{}", c.base_url.trim_end_matches('/'), path);
        let mut req = self
            .http
            .post(&url)
            .header("accept", "text/event-stream")
            .json(&self.request_body(p));
        if let Some(key) = &c.api_key {
            req = req.bearer_auth(key);
            if c.api == ApiMode::Anthropic {
                req = req.header("x-api-key", key);
            }
        }
        if c.api == ApiMode::Anthropic {
            req = req.header("anthropic-version", "2023-06-01");
        }
        let resp = req.send().await.with_context(|| format!("POST {url}"))?;
        let status = resp.status();
        if !status.is_success() {
            let text = resp.text().await.unwrap_or_default();
            let snippet: String = text.chars().take(400).collect();
            bail!("LLM HTTP {status} from {url}: {snippet}");
        }
        Ok(sse_events(resp.bytes_stream(), c.api))
    }
}

struct SseState<S> {
    body: S,
    buf: Vec<u8>,
    pending: VecDeque<anyhow::Result<LlmEvent>>,
    api: ApiMode,
    done: bool,
}

/// Turn a byte stream of SSE into normalized events. Handles chunk boundaries
/// anywhere (including inside UTF-8 sequences) by only decoding whole lines.
pub fn sse_events<S, B, E>(body: S, api: ApiMode) -> LlmStream
where
    S: Stream<Item = Result<B, E>> + Send + Unpin + 'static,
    B: AsRef<[u8]>,
    E: std::error::Error + Send + Sync + 'static,
{
    let st = SseState {
        body,
        buf: Vec::new(),
        pending: VecDeque::new(),
        api,
        done: false,
    };
    Box::pin(futures::stream::unfold(st, |mut st| async move {
        loop {
            if let Some(ev) = st.pending.pop_front() {
                return Some((ev, st));
            }
            if st.done {
                return None;
            }
            match st.body.next().await {
                Some(Ok(bytes)) => {
                    st.buf.extend_from_slice(bytes.as_ref());
                    while let Some(pos) = st.buf.iter().position(|&b| b == b'\n') {
                        let line: Vec<u8> = st.buf.drain(..=pos).collect();
                        let line = String::from_utf8_lossy(&line);
                        if handle_line(line.trim_end_matches(['\r', '\n']), st.api, &mut st.pending)
                        {
                            st.done = true;
                            break;
                        }
                    }
                }
                Some(Err(e)) => {
                    st.done = true;
                    st.pending
                        .push_back(Err(anyhow!(e).context("reading LLM stream")));
                }
                None => {
                    st.done = true;
                    let rest = String::from_utf8_lossy(&st.buf).to_string();
                    st.buf.clear();
                    handle_line(rest.trim(), st.api, &mut st.pending);
                }
            }
        }
    }))
}

/// Process one SSE line. Returns true when the stream is logically finished.
fn handle_line(line: &str, api: ApiMode, out: &mut VecDeque<anyhow::Result<LlmEvent>>) -> bool {
    let Some(data) = line.strip_prefix("data:") else {
        return false; // `event:`, comments, blank lines
    };
    let data = data.trim();
    if data == "[DONE]" {
        return true;
    }
    let Ok(v) = serde_json::from_str::<Value>(data) else {
        return false;
    };
    let text_of = |v: &Value| v.as_str().filter(|s| !s.is_empty()).map(str::to_string);
    match api {
        ApiMode::OpenAi => {
            if let Some(err) = v.get("error") {
                out.push_back(Err(anyhow!("LLM stream error: {err}")));
                return true;
            }
            if let Some(delta) = v.pointer("/choices/0/delta") {
                for k in ["reasoning", "reasoning_content"] {
                    if let Some(t) = delta.get(k).and_then(text_of) {
                        out.push_back(Ok(LlmEvent::Reasoning(t)));
                    }
                }
                if let Some(t) = delta.get("content").and_then(text_of) {
                    out.push_back(Ok(LlmEvent::Text(t)));
                }
            }
            false
        }
        ApiMode::Anthropic => match v.get("type").and_then(Value::as_str) {
            Some("content_block_delta") => {
                let d = &v["delta"];
                match d.get("type").and_then(Value::as_str) {
                    Some("text_delta") => {
                        if let Some(t) = d.get("text").and_then(text_of) {
                            out.push_back(Ok(LlmEvent::Text(t)));
                        }
                    }
                    Some("thinking_delta") => {
                        if let Some(t) = d.get("thinking").and_then(text_of) {
                            out.push_back(Ok(LlmEvent::Reasoning(t)));
                        }
                    }
                    _ => {}
                }
                false
            }
            Some("message_stop") => true,
            Some("error") => {
                out.push_back(Err(anyhow!("LLM stream error: {}", v["error"])));
                true
            }
            _ => false,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn collect(chunks: Vec<&'static [u8]>, api: ApiMode) -> Vec<LlmEvent> {
        let s = futures::stream::iter(chunks.into_iter().map(Ok::<_, std::io::Error>));
        sse_events(s, api).map(|r| r.unwrap()).collect().await
    }

    #[tokio::test]
    async fn openai_sse_split_utf8() {
        let full = "data: {\"choices\":[{\"delta\":{\"reasoning\":\"hmm\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"안녕\"}}]}\n\ndata: [DONE]\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"late\"}}]}\n";
        let bytes: &'static [u8] = full.as_bytes();
        // split inside the multibyte Hangul sequence
        let cut = full.find("안").unwrap() + 1;
        let evs = collect(vec![&bytes[..cut], &bytes[cut..]], ApiMode::OpenAi).await;
        assert_eq!(
            evs,
            vec![
                LlmEvent::Reasoning("hmm".into()),
                LlmEvent::Text("안녕".into())
            ]
        );
    }

    #[tokio::test]
    async fn anthropic_sse() {
        let full = "event: message_start\ndata: {\"type\":\"message_start\"}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"t\"}}\n\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"{\\\"a\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n";
        let evs = collect(vec![full.as_bytes()], ApiMode::Anthropic).await;
        assert_eq!(
            evs,
            vec![
                LlmEvent::Reasoning("t".into()),
                LlmEvent::Text("{\"a".into())
            ]
        );
    }

    #[test]
    fn request_bodies() {
        let mut cfg = Config::default();
        let p = Prompt {
            system: "S".into(),
            user: "U".into(),
            screenshot_png_b64: None,
            history: vec![(
                "U0".into(),
                "{\"action\":\"done\",\"summary\":\"x\"}".into(),
            )],
        };
        let b = LlmClient::new(cfg.clone()).unwrap().request_body(&p);
        let roles: Vec<&str> = b["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["role"].as_str().unwrap())
            .collect();
        assert_eq!(roles, ["system", "user", "assistant", "user"]);
        assert_eq!(b["reasoning_effort"], "low");
        assert_eq!(b["stream"], true);
        assert_eq!(b["max_tokens"], 1024);
        assert!(b.get("vllm_xargs").is_none());
        cfg.reasoning_effort.clear();
        cfg.allow_han = true;
        let b = LlmClient::new(cfg.clone()).unwrap().request_body(&p);
        assert!(b.get("reasoning_effort").is_none());
        assert_eq!(b["vllm_xargs"]["allow_han"], true);
        cfg.api = ApiMode::Anthropic;
        let b = LlmClient::new(cfg).unwrap().request_body(&p);
        assert_eq!(b["system"], "S");
        assert_eq!(b["messages"][0]["content"], "U0");
        assert_eq!(b["messages"][2]["content"], "U");
    }
}
