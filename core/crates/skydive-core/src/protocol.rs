//! Wire types for the host <-> core NDJSON bridge (see docs/PROTOCOL.md).

use serde::{Deserialize, Serialize};

fn is_false(b: &bool) -> bool {
    !*b
}

/// Compact accessibility-tree node. `id` is only stable within one observation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Element {
    pub id: String,
    pub role: String,
    #[serde(default)]
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame: Option<[f64; 4]>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

impl Element {
    pub fn new(id: &str, role: &str, label: &str, value: Option<&str>) -> Self {
        Element {
            id: id.into(),
            role: role.into(),
            label: label.into(),
            value: value.map(Into::into),
            frame: None,
            enabled: None,
        }
    }
}

/// The verb of an action, tagged by `"action"`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum ActionKind {
    Click {
        target: String,
    },
    Type {
        text: String,
    },
    Key {
        keys: String,
    },
    Scroll {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target: Option<String>,
        #[serde(default)]
        dy: i32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dx: Option<i32>,
    },
    OpenApp {
        name: String,
    },
    Wait {
        #[serde(default)]
        ms: u64,
    },
    Done {
        #[serde(default)]
        summary: String,
    },
    Ask {
        #[serde(default)]
        question: String,
    },
}

/// One action as emitted by the LLM: `{"action":"click","target":"e3","irreversible":true}`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Action {
    #[serde(flatten)]
    pub kind: ActionKind,
    #[serde(default, skip_serializing_if = "is_false")]
    pub irreversible: bool,
}

impl Action {
    pub fn new(kind: ActionKind) -> Self {
        Action {
            kind,
            irreversible: false,
        }
    }

    /// `done` / `ask` end the task and are not sent to the host for execution.
    pub fn is_terminal(&self) -> bool {
        matches!(self.kind, ActionKind::Done { .. } | ActionKind::Ask { .. })
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string(self).unwrap_or_default()
    }
}

/// Host (Swift) -> Core (Rust).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostMsg {
    Start {
        task: String,
    },
    Observation {
        seq: u64,
        app: String,
        ui: Vec<Element>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        screenshot_png_b64: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        note: Option<String>,
    },
    ActionResult {
        id: String,
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    Confirm {
        id: String,
        approved: bool,
    },
    Interrupt {
        text: String,
    },
    /// Forget the conversation memory (multi-turn context across tasks).
    Reset,
    Shutdown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LogLevel {
    Debug,
    Info,
    Warn,
}

/// Core (Rust) -> Host (Swift).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CoreMsg {
    Ready {
        model: String,
        base_url: String,
    },
    RequestObservation {
        seq: u64,
    },
    Action {
        id: String,
        step: u32,
        action: Action,
    },
    ConfirmRequest {
        id: String,
        action: Action,
        reason: String,
    },
    Metrics {
        step: u32,
        ttft_ms: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        first_action_ms: Option<u64>,
        total_ms: u64,
        actions: u32,
    },
    Log {
        level: LogLevel,
        message: String,
    },
    Finished {
        summary: String,
        steps: u32,
        ok: bool,
    },
    Error {
        message: String,
    },
}

impl CoreMsg {
    pub fn log(level: LogLevel, message: impl Into<String>) -> Self {
        CoreMsg::Log {
            level,
            message: message.into(),
        }
    }

    pub fn to_line(&self) -> String {
        serde_json::to_string(self).expect("CoreMsg serializes")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn action_roundtrip() {
        let a: Action = serde_json::from_str(r#"{"action":"click","target":"e3"}"#).unwrap();
        assert_eq!(
            a.kind,
            ActionKind::Click {
                target: "e3".into()
            }
        );
        assert!(!a.irreversible);
        assert_eq!(a.to_json(), r#"{"action":"click","target":"e3"}"#);

        let a: Action =
            serde_json::from_str(r#"{"action":"click","target":"e4","irreversible":true}"#)
                .unwrap();
        assert!(a.irreversible);
        assert_eq!(
            a.to_json(),
            r#"{"action":"click","target":"e4","irreversible":true}"#
        );

        let a: Action = serde_json::from_str(r#"{"action":"open_app","name":"Notes"}"#).unwrap();
        assert_eq!(
            a.kind,
            ActionKind::OpenApp {
                name: "Notes".into()
            }
        );
        let a: Action =
            serde_json::from_str(r#"{"action":"scroll","target":"e1","dy":-5}"#).unwrap();
        assert_eq!(
            a.kind,
            ActionKind::Scroll {
                target: Some("e1".into()),
                dy: -5,
                dx: None
            }
        );
        assert!(serde_json::from_str::<Action>(r#"{"action":"fly"}"#).is_err());
    }

    #[test]
    fn messages_roundtrip() {
        let m: HostMsg = serde_json::from_str(
            r#"{"type":"observation","seq":3,"app":"Notes","ui":[{"id":"e1","role":"window","label":"x"}]}"#,
        )
        .unwrap();
        assert!(matches!(m, HostMsg::Observation { seq: 3, .. }));
        let m: HostMsg = serde_json::from_str(r#"{"type":"shutdown"}"#).unwrap();
        assert_eq!(m, HostMsg::Shutdown);

        let line = CoreMsg::Action {
            id: "s1a1".into(),
            step: 1,
            action: Action::new(ActionKind::Key {
                keys: "cmd+s".into(),
            }),
        }
        .to_line();
        assert_eq!(
            line,
            r#"{"type":"action","id":"s1a1","step":1,"action":{"action":"key","keys":"cmd+s"}}"#
        );
        let line = CoreMsg::RequestObservation { seq: 1 }.to_line();
        assert_eq!(line, r#"{"type":"request_observation","seq":1}"#);
    }
}
