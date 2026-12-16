//! End-to-end: in-process mock-llm (ephemeral port) + agent loop + simulated desktop.

use std::time::Duration;

use mock_llm::MockConfig;
use skydive_core::protocol::{ActionKind, CoreMsg};
use skydive_core::sim::SimIo;
use skydive_core::{Agent, ApiMode, Config, LlmClient, RunOutcome};

async fn start_mock(api_key: Option<&str>) -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let cfg = MockConfig {
        api_key: api_key.map(Into::into),
        chunk_delay: Duration::from_millis(10),
        verbose: false,
        ..Default::default()
    };
    tokio::spawn(async move { mock_llm::serve(listener, cfg).await.unwrap() });
    format!("http://{addr}/v1")
}

fn agent(base_url: String, api: ApiMode, key: Option<&str>) -> Agent {
    let cfg = Config {
        base_url,
        api,
        api_key: key.map(Into::into),
        ..Default::default()
    };
    let mut a = Agent::new(LlmClient::new(cfg).unwrap());
    a.host_timeout = Duration::from_secs(10);
    a.llm_idle_timeout = Duration::from_secs(10);
    a
}

fn metrics(io: &SimIo) -> Vec<(u64, Option<u64>, u64, u32)> {
    io.events
        .iter()
        .filter_map(|e| match e {
            CoreMsg::Metrics {
                ttft_ms,
                first_action_ms,
                total_ms,
                actions,
                ..
            } => Some((*ttft_ms, *first_action_ms, *total_ms, *actions)),
            _ => None,
        })
        .collect()
}

async fn write_note(api: ApiMode) {
    let url = start_mock(Some("test-key")).await;
    let a = agent(url, api, Some("test-key"));
    let mut io = SimIo::new(true);
    let out = a
        .run_task(&mut io, "메모에 '안녕 Skydive' 라고 쓰고 저장해줘")
        .await
        .unwrap();
    assert!(
        matches!(out, RunOutcome::Finished { ok: true, .. }),
        "{out:?}\n{:#?}",
        io.events
    );
    assert_eq!(io.desktop.text, "안녕 Skydive");
    assert_eq!(io.desktop.status, "saved");

    // Turn 1 dispatched 3 actions; the first went out well before the stream ended.
    let m = metrics(&io);
    assert_eq!(m.len(), 2, "{m:?}");
    let (_ttft, first, total, n) = m[0];
    assert_eq!(n, 3);
    assert!(
        first.unwrap() < total,
        "pipelining: first_action {first:?} < total {total}"
    );

    // Wire order proves pipelining too: an action precedes later actions without
    // waiting; the type action carries the quoted text.
    let typed: Vec<_> = io
        .events
        .iter()
        .filter_map(|e| match e {
            CoreMsg::Action { action, .. } => match &action.kind {
                ActionKind::Type { text } => Some(text.clone()),
                _ => None,
            },
            _ => None,
        })
        .collect();
    assert_eq!(typed, vec!["안녕 Skydive".to_string()]);
    assert!(matches!(
        io.events.last(),
        Some(CoreMsg::Finished {
            ok: true,
            steps: 2,
            ..
        })
    ));
    assert!(!io
        .events
        .iter()
        .any(|e| matches!(e, CoreMsg::ConfirmRequest { .. })));
}

#[tokio::test]
async fn openai_write_note() {
    write_note(ApiMode::OpenAi).await;
}

#[tokio::test]
async fn anthropic_write_note() {
    write_note(ApiMode::Anthropic).await;
}

#[tokio::test]
async fn delete_requires_confirm() {
    for api in [ApiMode::OpenAi, ApiMode::Anthropic] {
        let url = start_mock(None).await;
        // approved
        let mut io = SimIo::new(true);
        io.desktop.text = "old".into();
        let out = agent(url.clone(), api, None)
            .run_task(&mut io, "Delete the note")
            .await
            .unwrap();
        assert!(
            matches!(out, RunOutcome::Finished { ok: true, .. }),
            "{out:?}"
        );
        let confirm_pos = io
            .events
            .iter()
            .position(
                |e| matches!(e, CoreMsg::ConfirmRequest { action, .. } if action.irreversible),
            )
            .expect("confirm_request emitted");
        let action_pos = io
            .events
            .iter()
            .position(|e| matches!(e, CoreMsg::Action { action, .. } if matches!(&action.kind, ActionKind::Click { target } if target == "e4")))
            .expect("delete executed after approval");
        assert!(confirm_pos < action_pos);
        assert_eq!(io.desktop.status, "deleted");

        // declined: nothing deleted, task ends not-ok
        let mut io = SimIo::new(false);
        io.desktop.text = "keep me".into();
        let out = agent(url, api, None)
            .run_task(&mut io, "메모 삭제해줘")
            .await
            .unwrap();
        assert!(
            matches!(out, RunOutcome::Finished { ok: false, .. }),
            "{out:?}"
        );
        assert_eq!(io.desktop.text, "keep me");
        assert!(!io
            .events
            .iter()
            .any(|e| matches!(e, CoreMsg::Action { .. })));
    }
}

#[tokio::test]
async fn interrupt_replans_with_correction() {
    let url = start_mock(None).await;
    let mut io = SimIo::new(true);
    // Interrupt right after the first action (click e2) is executed; the type
    // action for 'first' is still streaming and must be cancelled.
    io.interrupt_after = Some((1, "no, write 'second' instead".into()));
    let out = agent(url, ApiMode::OpenAi, None)
        .run_task(&mut io, "write 'first' and save")
        .await
        .unwrap();
    assert!(
        matches!(out, RunOutcome::Finished { ok: true, .. }),
        "{out:?}"
    );
    assert_eq!(io.desktop.text, "second");
    assert_eq!(io.desktop.status, "saved");
}

#[tokio::test]
async fn bad_key_reports_error() {
    let url = start_mock(Some("right")).await;
    let mut io = SimIo::new(true);
    let out = agent(url, ApiMode::OpenAi, Some("wrong"))
        .run_task(&mut io, "x")
        .await
        .unwrap();
    assert!(matches!(out, RunOutcome::Finished { ok: false, .. }));
    assert!(io
        .events
        .iter()
        .any(|e| matches!(e, CoreMsg::Error { message } if message.contains("401"))));
}

/// One compound command: the mock batches all steps naively; the core must cut the batch after
/// each screen-changing click and re-observe, so no stale id is ever clicked.
#[tokio::test]
async fn compound_browser_command_reobserves() {
    let url = start_mock(None).await;
    let a = agent(url, ApiMode::OpenAi, None);
    let mut io = SimIo::new(true);
    let out = a
        .run_task(&mut io, "README 열고 뒤로 가서 mac 폴더 열어줘")
        .await
        .unwrap();
    assert!(
        matches!(out, RunOutcome::Finished { ok: true, .. }),
        "{out:?}"
    );
    assert_eq!(io.desktop.browser.path, "/mac");
    // open_app + README + Back + mac, one per turn, nothing stale.
    let targets: Vec<String> = io
        .events
        .iter()
        .filter_map(|e| match e {
            CoreMsg::Action { action, .. } => Some(action.to_json()),
            _ => None,
        })
        .collect();
    assert_eq!(targets.len(), 4, "{targets:#?}");
    // every turn dispatched at most one action (the naive batch was cut)
    assert!(metrics(&io).iter().all(|m| m.3 <= 1), "{:?}", metrics(&io));
    assert!(targets[3].contains("e46"), "{targets:#?}");
}

/// Follow-up commands keep the conversation (multi-turn across tasks) until `reset`.
#[tokio::test]
async fn follow_up_tasks_share_memory() {
    let url = start_mock(None).await;
    let a = agent(url, ApiMode::Anthropic, None);
    let mut io = SimIo::new(true);
    let r1 = a.run_task(&mut io, "README 열어줘").await.unwrap();
    assert!(matches!(r1, RunOutcome::Finished { ok: true, .. }));
    assert_eq!(io.desktop.browser.path, "/README.md");
    let remembered = a.memory_len();
    assert!(remembered >= 2, "turns remembered: {remembered}");
    let r2 = a
        .run_task(&mut io, "뒤로 가서 mac 폴더 열어줘")
        .await
        .unwrap();
    assert!(
        matches!(r2, RunOutcome::Finished { ok: true, .. }),
        "{r2:?}"
    );
    assert_eq!(io.desktop.browser.path, "/mac");
    assert!(a.memory_len() > remembered);
    // a Notes task after Browser tasks switches back to Notes by itself
    let r3 = a
        .run_task(&mut io, "메모에 '다 했다' 라고 써줘")
        .await
        .unwrap();
    assert!(matches!(r3, RunOutcome::Finished { ok: true, .. }));
    assert_eq!(
        (io.desktop.front.as_str(), io.desktop.text.as_str()),
        ("Notes", "다 했다")
    );
    a.reset();
    assert_eq!(a.memory_len(), 0);
}

/// A model that keeps clicking the same element is warned after 3 identical turns and stopped
/// after 5, instead of looping until `max_steps` (seen live: "뉴스를 눌러줘" clicked one link 9 times).
#[tokio::test]
async fn repeated_action_is_stopped() {
    let url = start_mock(None).await;
    let a = agent(url, ApiMode::OpenAi, None);
    let mut io = SimIo::new(true);
    let out = a.run_task(&mut io, "stuck: keep clicking").await.unwrap();
    let RunOutcome::Finished { ok, summary, steps } = out else {
        panic!("{out:?}")
    };
    assert!(!ok);
    assert!(summary.starts_with("stuck:"), "{summary}");
    assert!(summary.contains(r#"[textfield "Note body"]"#), "names the element: {summary}");
    assert_eq!(steps, 5);
    let clicks = io
        .events
        .iter()
        .filter(|e| matches!(e, CoreMsg::Action { .. }))
        .count();
    assert_eq!(clicks, 5);
}

// ---- live mode (protocol v0.3, docs/LIVE.md) ----

use skydive_core::protocol::LiveState;
use skydive_core::LiveAgent;

fn live_agent(base_url: String, context_chars: Option<usize>) -> LiveAgent {
    let mut cfg = Config {
        base_url,
        ..Default::default()
    };
    if let Some(c) = context_chars {
        cfg.context_chars = c;
    }
    let mut a = LiveAgent::new(LlmClient::new(cfg).unwrap());
    a.host_timeout = Duration::from_secs(10);
    a.llm_idle_timeout = Duration::from_secs(10);
    a.recorded = Some(Vec::new());
    a
}

fn finished(io: &SimIo) -> Vec<(bool, String)> {
    io.events
        .iter()
        .filter_map(|e| match e {
            CoreMsg::Finished { ok, summary, .. } => Some((*ok, summary.clone())),
            _ => None,
        })
        .collect()
}

/// Several spoken commands in one session: follow-ups resolve against earlier ones, and every
/// request is the previous request plus new messages (what the server's prefix cache needs).
#[tokio::test]
async fn live_session_is_one_append_only_timeline() {
    let url = start_mock(None).await;
    let mut a = live_agent(url, None);
    let mut io = SimIo::live(
        true,
        &[
            "README 열고 뒤로 가서 mac 폴더 열어줘",
            "뒤로 가서 docs 폴더 열어줘",
            "메모에 '다 했다' 라고 쓰고 저장해줘",
        ],
    );
    a.run(&mut io, None).await.unwrap();
    let f = finished(&io);
    assert_eq!(f.len(), 3, "{f:?}");
    assert!(f.iter().all(|(ok, _)| *ok), "{f:?}");
    assert_eq!(io.desktop.browser.path, "/docs");
    assert_eq!(io.desktop.text, "다 했다");

    let prompts = a.recorded.as_ref().unwrap();
    assert!(prompts.len() >= 8);
    for w in prompts.windows(2) {
        assert!(
            w[1].messages.starts_with(&w[0].messages),
            "request is not an extension of the previous one"
        );
    }
    // the Browser screen was sent in full once per navigation at most, never re-sent unchanged
    let last = prompts.last().unwrap();
    let all: String = last.messages.iter().map(|m| m.text.as_str()).collect();
    assert!(all.contains("<said at="));
    assert!(all.contains("<changes app="), "diffs are used");
    // speech started before each final utterance -> observe + prefill while "speaking"
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(a.warmups.load(std::sync::atomic::Ordering::SeqCst), 3);
    // the observation after a screen-changing click waits for the screen to settle
    assert!(io.events.iter().any(|e| matches!(
        e,
        CoreMsg::RequestObservation { settle: true, .. }
    )));
}

/// The user grabs the mouse mid-task: nothing more runs, the goal is paused, the session lives on.
#[tokio::test]
async fn live_user_takeover_pauses_and_session_continues() {
    let url = start_mock(None).await;
    let mut a = live_agent(url, None);
    let mut io = SimIo::live(
        true,
        &["README 열고 뒤로 가서 mac 폴더 열어줘", "메모에 '나중에' 라고 써줘"],
    );
    io.takeover_after = Some(2); // after open_app + README
    a.run(&mut io, None).await.unwrap();
    let f = finished(&io);
    assert_eq!(f.len(), 2, "{f:?}");
    assert!(!f[0].0 && f[0].1.starts_with("paused"), "{f:?}");
    assert!(f[1].0, "{f:?}");
    assert_eq!(io.desktop.browser.path, "/README.md", "Back/mac never ran");
    assert!(io
        .events
        .iter()
        .any(|e| matches!(e, CoreMsg::State { state: LiveState::Paused })));
    let all: String = a.timeline.messages.iter().map(|m| m.text.as_str()).collect();
    assert!(all.contains("<user_took_over kind=\"mouse\"/>"));
}

/// An action with no visible effect shows up as "(no change)"; repeating it is stopped.
#[tokio::test]
async fn live_no_change_and_loop_guard() {
    let url = start_mock(None).await;
    let mut a = live_agent(url, None);
    let mut io = SimIo::live(true, &["stuck: keep clicking"]);
    a.run(&mut io, None).await.unwrap();
    let f = finished(&io);
    assert_eq!(f.len(), 1);
    assert!(!f[0].0 && f[0].1.starts_with("stuck:"), "{f:?}");
    let all: String = a.timeline.messages.iter().map(|m| m.text.as_str()).collect();
    assert!(all.contains("(no change)"));
}

/// A long session is compacted into <memory> and keeps working.
#[tokio::test]
async fn live_compaction_keeps_working() {
    let url = start_mock(None).await;
    let mut a = live_agent(url, Some(4000));
    let mut io = SimIo::live(
        true,
        &[
            "README 열어줘",
            "뒤로 가서 mac 폴더 열어줘",
            "뒤로 가서 docs 폴더 열어줘",
            "메모에 '압축' 라고 써줘",
        ],
    );
    a.run(&mut io, None).await.unwrap();
    let f = finished(&io);
    assert_eq!(f.len(), 4, "{f:?}");
    assert!(f.iter().all(|(ok, _)| *ok), "{f:?}");
    assert!(a.compactions >= 1);
    let first = &a.timeline.messages[0].text;
    assert!(first.starts_with("<memory>"), "{first}");
}
