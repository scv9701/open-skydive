//! Deterministic OpenAI/Anthropic-compatible streaming stub used for E2E tests.

pub mod policy;

use std::sync::Arc;
use std::time::Duration;

use axum::body::{Body, Bytes};
use axum::extract::State;
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde_json::{json, Value};

#[derive(Debug, Clone)]
pub struct MockConfig {
    /// Model id reported by `/v1/models` (requests may name any model).
    pub model: String,
    /// If set, require `Authorization: Bearer <key>` or `x-api-key: <key>`.
    pub api_key: Option<String>,
    /// Delay between SSE chunks.
    pub chunk_delay: Duration,
    /// Log each request to stderr.
    pub verbose: bool,
}

impl Default for MockConfig {
    fn default() -> Self {
        MockConfig {
            model: "qwen4-35b-a3b".into(),
            api_key: None,
            chunk_delay: Duration::from_millis(15),
            verbose: true,
        }
    }
}

type Shared = Arc<MockConfig>;

pub fn router(cfg: MockConfig) -> Router {
    Router::new()
        .route("/v1/models", get(models))
        .route("/v1/chat/completions", post(chat_completions))
        .route("/v1/messages", post(messages))
        .with_state(Arc::new(cfg))
}

/// Serve on an already-bound listener (lets tests use port 0).
pub async fn serve(listener: tokio::net::TcpListener, cfg: MockConfig) -> std::io::Result<()> {
    axum::serve(listener, router(cfg)).await
}

fn authorized(cfg: &MockConfig, h: &HeaderMap) -> bool {
    let Some(key) = &cfg.api_key else { return true };
    let get = |n: header::HeaderName| h.get(n).and_then(|v| v.to_str().ok()).map(str::trim);
    get(header::AUTHORIZATION).and_then(|v| v.strip_prefix("Bearer ")) == Some(key.as_str())
        || get(header::HeaderName::from_static("x-api-key")) == Some(key.as_str())
}

fn unauthorized() -> Response {
    (
        StatusCode::UNAUTHORIZED,
        Json(json!({"error":{"message":"invalid api key","type":"authentication_error"}})),
    )
        .into_response()
}

async fn models(State(cfg): State<Shared>, h: HeaderMap) -> Response {
    if !authorized(&cfg, &h) {
        return unauthorized();
    }
    Json(json!({"object":"list","data":[{"id":cfg.model,"object":"model","created":0,"owned_by":"open-skydive-mock"}]}))
        .into_response()
}

fn sse_response(frames: Vec<String>, delay: Duration) -> Response {
    let stream = futures::stream::unfold(
        (frames.into_iter(), true),
        move |(mut it, first)| async move {
            let f = it.next()?;
            if !first && !delay.is_zero() {
                tokio::time::sleep(delay).await;
            }
            Some((
                Ok::<_, std::convert::Infallible>(Bytes::from(f)),
                (it, false),
            ))
        },
    );
    Response::builder()
        .header(header::CONTENT_TYPE, "text/event-stream")
        .header(header::CACHE_CONTROL, "no-cache")
        .body(Body::from_stream(stream))
        .expect("valid response")
}

fn bad_request(msg: &str) -> Response {
    (
        StatusCode::BAD_REQUEST,
        Json(json!({"error":{"message":msg,"type":"invalid_request_error"}})),
    )
        .into_response()
}

const REASONING: &str = "Reading the task and the UI tree; planning the next actions.";

async fn chat_completions(State(cfg): State<Shared>, h: HeaderMap, body: Bytes) -> Response {
    if !authorized(&cfg, &h) {
        return unauthorized();
    }
    let Ok(req) = serde_json::from_slice::<Value>(&body) else {
        return bad_request("body must be JSON");
    };
    let model = req["model"].as_str().unwrap_or(&cfg.model).to_string();
    let stream = req["stream"].as_bool().unwrap_or(false);
    let effort = req["reasoning_effort"].as_str().unwrap_or("").to_string();
    let reasoning = !effort.is_empty() && effort != "none";
    let (rule, text) = policy::respond(&policy::request_text(&req));
    if cfg.verbose {
        eprintln!(
            "[mock-llm] POST /v1/chat/completions model={model} stream={stream} effort={} -> {rule:?} ({} lines)",
            if effort.is_empty() { "-" } else { &effort },
            text.lines().count()
        );
    }
    let id = "chatcmpl-mock";
    if !stream {
        let mut msg = json!({"role":"assistant","content":text});
        if reasoning {
            msg["reasoning"] = json!(REASONING);
        }
        return Json(json!({
            "id": id, "object": "chat.completion", "created": 0, "model": model,
            "choices": [{"index":0,"message":msg,"finish_reason":"stop"}],
            "usage": {"prompt_tokens":0,"completion_tokens":0,"total_tokens":0}
        }))
        .into_response();
    }
    let chunk = |delta: Value, finish: Value| {
        let v = json!({"id":id,"object":"chat.completion.chunk","created":0,"model":model,
            "choices":[{"index":0,"delta":delta,"finish_reason":finish}]});
        format!("data: {v}\n\n")
    };
    let mut frames = vec![chunk(json!({"role":"assistant","content":""}), Value::Null)];
    if reasoning {
        for r in policy::chunk_text(REASONING).chunks(3) {
            frames.push(chunk(json!({"reasoning": r.concat()}), Value::Null));
        }
    }
    for c in policy::chunk_text(&text) {
        frames.push(chunk(json!({"content": c}), Value::Null));
    }
    frames.push(chunk(json!({}), json!("stop")));
    frames.push("data: [DONE]\n\n".into());
    sse_response(frames, cfg.chunk_delay)
}

async fn messages(State(cfg): State<Shared>, h: HeaderMap, body: Bytes) -> Response {
    if !authorized(&cfg, &h) {
        return unauthorized();
    }
    let Ok(req) = serde_json::from_slice::<Value>(&body) else {
        return bad_request("body must be JSON");
    };
    let model = req["model"].as_str().unwrap_or(&cfg.model).to_string();
    let stream = req["stream"].as_bool().unwrap_or(false);
    let (rule, text) = policy::respond(&policy::request_text(&req));
    if cfg.verbose {
        eprintln!(
            "[mock-llm] POST /v1/messages model={model} stream={stream} -> {rule:?} ({} lines)",
            text.lines().count()
        );
    }
    let id = "msg_mock";
    let usage = json!({"input_tokens":0,"output_tokens":0});
    if !stream {
        return Json(json!({
            "id": id, "type": "message", "role": "assistant", "model": model,
            "content": [{"type":"text","text":text}],
            "stop_reason": "end_turn", "stop_sequence": null, "usage": usage
        }))
        .into_response();
    }
    let ev = |name: &str, v: Value| format!("event: {name}\ndata: {v}\n\n");
    let mut frames = vec![
        ev(
            "message_start",
            json!({"type":"message_start","message":{"id":id,"type":"message","role":"assistant","model":model,"content":[],"stop_reason":null,"stop_sequence":null,"usage":usage}}),
        ),
        ev(
            "content_block_start",
            json!({"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}),
        ),
        ev("ping", json!({"type":"ping"})),
    ];
    for c in policy::chunk_text(&text) {
        frames.push(ev(
            "content_block_delta",
            json!({"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":c}}),
        ));
    }
    frames.push(ev(
        "content_block_stop",
        json!({"type":"content_block_stop","index":0}),
    ));
    frames.push(ev(
        "message_delta",
        json!({"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":0}}),
    ));
    frames.push(ev("message_stop", json!({"type":"message_stop"})));
    sse_response(frames, cfg.chunk_delay)
}
