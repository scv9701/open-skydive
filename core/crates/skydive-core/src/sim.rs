//! In-process simulated desktop (docs/PROTOCOL.md "Simulated desktop") and an
//! [`Io`] implementation that plays the host against it.

use std::collections::VecDeque;
use std::io::Write;

use crate::agent::Io;
use crate::protocol::{Action, ActionKind, CoreMsg, Element, HostMsg};

pub const SIM_APP: &str = "Notes";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SimDesktop {
    pub text: String,
    /// `unsaved` / `saved` / `deleted`
    pub status: String,
    pub focused: Option<String>,
}

impl Default for SimDesktop {
    fn default() -> Self {
        SimDesktop {
            text: String::new(),
            status: "unsaved".into(),
            focused: None,
        }
    }
}

impl SimDesktop {
    pub fn ui(&self) -> Vec<Element> {
        vec![
            Element::new("e1", "window", "Untitled note", None),
            Element::new("e2", "textfield", "Note body", Some(&self.text)),
            Element::new("e3", "button", "Save", None),
            Element::new("e4", "button", "Delete note", None),
            Element::new("e5", "statictext", "status", Some(&self.status)),
        ]
    }

    fn save(&mut self) {
        self.status = "saved".into();
    }

    /// Execute one action. `Err` => `action_result ok=false`.
    pub fn apply(&mut self, a: &Action) -> Result<(), String> {
        match &a.kind {
            ActionKind::Click { target } => match target.as_str() {
                "e1" | "e5" => {
                    self.focused = None;
                    Ok(())
                }
                "e2" => {
                    self.focused = Some("e2".into());
                    Ok(())
                }
                "e3" => {
                    self.save();
                    Ok(())
                }
                "e4" => {
                    self.text.clear();
                    self.status = "deleted".into();
                    Ok(())
                }
                other => Err(format!("unknown target {other}")),
            },
            ActionKind::Type { text } => {
                if self.focused.as_deref() == Some("e2") {
                    self.text.push_str(text);
                    self.status = "unsaved".into();
                    Ok(())
                } else {
                    Err("no focused text field".into())
                }
            }
            ActionKind::Key { keys } => {
                if keys.to_lowercase().replace(' ', "") == "cmd+s" {
                    self.save();
                }
                Ok(())
            }
            ActionKind::Scroll { target, .. } => match target.as_deref() {
                None | Some("e1" | "e2" | "e3" | "e4" | "e5") => Ok(()),
                Some(other) => Err(format!("unknown target {other}")),
            },
            ActionKind::OpenApp { name } => {
                if name.eq_ignore_ascii_case(SIM_APP) {
                    Ok(())
                } else {
                    Err(format!("app {name} not available in the simulator"))
                }
            }
            ActionKind::Wait { .. } | ActionKind::Done { .. } | ActionKind::Ask { .. } => Ok(()),
        }
    }
}

/// Plays the host side against a [`SimDesktop`]: answers observations,
/// executes actions, auto-answers confirms. Records every core message.
pub struct SimIo {
    pub desktop: SimDesktop,
    pub events: Vec<CoreMsg>,
    /// Answer to every `confirm_request`.
    pub approve_confirms: bool,
    /// Print each core message as NDJSON to stdout.
    pub echo: bool,
    /// Inject `interrupt{text}` right after this many actions were executed.
    pub interrupt_after: Option<(usize, String)>,
    executed: usize,
    inbox: VecDeque<HostMsg>,
}

impl SimIo {
    pub fn new(approve_confirms: bool) -> Self {
        SimIo {
            desktop: SimDesktop::default(),
            events: Vec::new(),
            approve_confirms,
            echo: false,
            interrupt_after: None,
            executed: 0,
            inbox: VecDeque::new(),
        }
    }
}

impl Io for SimIo {
    async fn send(&mut self, msg: CoreMsg) -> anyhow::Result<()> {
        if self.echo {
            let mut out = std::io::stdout().lock();
            writeln!(out, "{}", msg.to_line())?;
            out.flush()?;
        }
        match &msg {
            CoreMsg::RequestObservation { seq } => self.inbox.push_back(HostMsg::Observation {
                seq: *seq,
                app: SIM_APP.into(),
                ui: self.desktop.ui(),
                screenshot_png_b64: None,
                note: None,
            }),
            CoreMsg::Action { id, action, .. } => {
                let r = self.desktop.apply(action);
                self.inbox.push_back(HostMsg::ActionResult {
                    id: id.clone(),
                    ok: r.is_ok(),
                    error: r.err(),
                });
                self.executed += 1;
                if let Some((n, text)) = &self.interrupt_after {
                    if self.executed == *n {
                        self.inbox
                            .push_back(HostMsg::Interrupt { text: text.clone() });
                    }
                }
            }
            CoreMsg::ConfirmRequest { id, .. } => self.inbox.push_back(HostMsg::Confirm {
                id: id.clone(),
                approved: self.approve_confirms,
            }),
            _ => {}
        }
        self.events.push(msg);
        Ok(())
    }

    async fn recv(&mut self) -> Option<HostMsg> {
        match self.inbox.pop_front() {
            Some(m) => Some(m),
            // Nothing to say until the core sends something: never resolve.
            None => std::future::pending().await,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn desktop_semantics() {
        let mut d = SimDesktop::default();
        let a = |k| Action::new(k);
        assert!(d.apply(&a(ActionKind::Type { text: "x".into() })).is_err());
        d.apply(&a(ActionKind::Click {
            target: "e2".into(),
        }))
        .unwrap();
        d.apply(&a(ActionKind::Type { text: "hi".into() })).unwrap();
        assert_eq!((d.text.as_str(), d.status.as_str()), ("hi", "unsaved"));
        d.apply(&a(ActionKind::Key {
            keys: "cmd+s".into(),
        }))
        .unwrap();
        assert_eq!(d.status, "saved");
        d.apply(&a(ActionKind::Click {
            target: "e4".into(),
        }))
        .unwrap();
        assert_eq!((d.text.as_str(), d.status.as_str()), ("", "deleted"));
        assert!(d
            .apply(&a(ActionKind::Click {
                target: "e9".into()
            }))
            .is_err());
        assert_eq!(d.ui()[4].value.as_deref(), Some("deleted"));
    }
}
