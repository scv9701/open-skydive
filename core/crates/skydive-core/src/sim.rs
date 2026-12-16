//! In-process simulated desktop (docs/PROTOCOL.md "Simulated desktop") and an
//! [`Io`] implementation that plays the host against it.

use std::collections::VecDeque;
use std::io::Write;

use crate::agent::Io;
use crate::protocol::{Action, ActionKind, CoreMsg, Element, HostMsg};

pub const SIM_APP: &str = "Notes";
pub const SIM_BROWSER: &str = "Browser";

/// Simulated desktop with two apps: `Notes` (frontmost at start) and `Browser`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SimDesktop {
    pub text: String,
    /// `unsaved` / `saved` / `deleted`
    pub status: String,
    pub focused: Option<String>,
    /// Frontmost app: `Notes` or `Browser`.
    pub front: String,
    pub browser: SimBrowser,
}

impl Default for SimDesktop {
    fn default() -> Self {
        SimDesktop {
            text: String::new(),
            status: "unsaved".into(),
            focused: None,
            front: SIM_APP.into(),
            browser: SimBrowser::default(),
        }
    }
}

/// Fake file browser over this repo's layout (docs/PROTOCOL.md "Simulated desktop: second app").
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SimBrowser {
    pub path: String,
    pub back: Vec<String>,
    /// Navigation counter; element ids are `e{20*gen+i}`.
    pub gen: u32,
}

impl Default for SimBrowser {
    fn default() -> Self {
        SimBrowser {
            path: "/".into(),
            back: Vec::new(),
            gen: 0,
        }
    }
}

/// Directory listing of the simulated tree, `None` for files / unknown paths.
pub fn sim_tree(path: &str) -> Option<&'static [&'static str]> {
    Some(match path {
        "/" => &["README.md", "core", "mac", "docs", "scripts"],
        "/core" => &["Cargo.toml", "crates", "README.md"],
        "/mac" => &["Package.swift", "README.md", "Sources"],
        "/docs" => &["ARCHITECTURE.md", "PROTOCOL.md", "RESEARCH.md"],
        "/scripts" => &["e2e.sh", "run-local-llm.sh", "build-app.sh"],
        "/core/crates" | "/mac/Sources" => &[],
        _ => return None,
    })
}

impl SimBrowser {
    fn id(&self, i: u32) -> String {
        format!("e{}", 20 * self.gen + i)
    }

    pub fn ui(&self) -> Vec<Element> {
        let mut v = vec![
            Element::new(
                &self.id(1),
                "window",
                &format!("open-skydive — {}", self.path),
                None,
            ),
            Element::new(&self.id(2), "button", "Back", None),
            Element::new(&self.id(3), "statictext", "path", Some(&self.path)),
        ];
        match sim_tree(&self.path) {
            Some(entries) => {
                for (k, name) in entries.iter().enumerate() {
                    v.push(Element::new(&self.id(4 + k as u32), "link", name, None));
                }
            }
            None => {
                let name = self.path.rsplit('/').next().unwrap_or("");
                v.push(Element::new(
                    &self.id(4),
                    "statictext",
                    "content",
                    Some(&format!("# {name}")),
                ));
            }
        }
        v
    }

    fn go_back(&mut self) -> Result<(), String> {
        let prev = self.back.pop().ok_or("no history")?;
        self.path = prev;
        self.gen += 1;
        Ok(())
    }

    fn apply(&mut self, a: &Action) -> Result<(), String> {
        match &a.kind {
            ActionKind::Click { target } => {
                let ui = self.ui();
                let el = ui
                    .iter()
                    .find(|e| &e.id == target)
                    .ok_or_else(|| format!("unknown target {target}"))?;
                if el.role == "link" {
                    let next = if self.path == "/" {
                        format!("/{}", el.label)
                    } else {
                        format!("{}/{}", self.path, el.label)
                    };
                    self.back.push(std::mem::replace(&mut self.path, next));
                    self.gen += 1;
                    Ok(())
                } else if el.label == "Back" {
                    self.go_back()
                } else {
                    Ok(())
                }
            }
            ActionKind::Type { .. } => Err("no text field in Browser".into()),
            ActionKind::Key { keys } => {
                if keys.to_lowercase().replace(' ', "") == "cmd+[" {
                    self.go_back()
                } else {
                    Ok(())
                }
            }
            _ => Ok(()),
        }
    }
}

impl SimDesktop {
    /// UI of the frontmost app.
    pub fn ui(&self) -> Vec<Element> {
        if self.front == SIM_BROWSER {
            self.browser.ui()
        } else {
            self.notes_ui()
        }
    }

    pub fn app(&self) -> &str {
        &self.front
    }

    pub fn notes_ui(&self) -> Vec<Element> {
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
        if let ActionKind::OpenApp { name } = &a.kind {
            let n = name.to_lowercase();
            return if n == "notes" || n == "메모" {
                self.front = SIM_APP.into();
                Ok(())
            } else if n == "browser" {
                self.front = SIM_BROWSER.into();
                Ok(())
            } else {
                Err(format!("app {name} not available in the simulator"))
            };
        }
        if self.front == SIM_BROWSER {
            return self.browser.apply(a);
        }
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
            ActionKind::OpenApp { .. } => unreachable!("handled above"),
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
    /// Live mode: messages the "user" sends, one at a time whenever the core is not acting.
    /// When it runs out while the core is idle, the host goes away (ends the run).
    pub script: VecDeque<HostMsg>,
    /// Live mode: send `user_activity{kind:"mouse"}` after this many executed actions.
    pub takeover_after: Option<usize>,
    live: bool,
    idle: bool,
    /// After a takeover the host drops actions until the core leaves `acting`.
    paused: bool,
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
            script: VecDeque::new(),
            takeover_after: None,
            live: false,
            idle: true,
            paused: false,
            executed: 0,
            inbox: VecDeque::new(),
        }
    }

    /// A live-mode host that will say each of `utterances` (a partial first, then the final text).
    pub fn live(approve_confirms: bool, utterances: &[&str]) -> Self {
        let mut io = SimIo::new(approve_confirms);
        io.live = true;
        for u in utterances {
            let partial: String = u.chars().take(3).collect();
            io.script.push_back(HostMsg::Utterance {
                text: partial,
                is_final: false,
            });
            io.script.push_back(HostMsg::Utterance {
                text: u.to_string(),
                is_final: true,
            });
        }
        io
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
            CoreMsg::RequestObservation { seq, .. } => {
                self.inbox.push_back(HostMsg::Observation {
                    seq: *seq,
                    app: self.desktop.app().to_string(),
                    ui: self.desktop.ui(),
                    screenshot_png_b64: None,
                    note: None,
                    regions: None,
                    crops: None,
                    settled_ms: None,
                })
            }
            CoreMsg::State { state } => {
                self.idle = *state != crate::protocol::LiveState::Acting;
                if self.idle {
                    self.paused = false;
                }
            }
            CoreMsg::Action { id, .. } if self.paused => {
                self.inbox.push_back(HostMsg::ActionResult {
                    id: id.clone(),
                    ok: false,
                    error: Some("paused by user".into()),
                });
            }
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
                if self.takeover_after == Some(self.executed) {
                    self.paused = true;
                    self.inbox.push_back(HostMsg::UserActivity {
                        kind: "mouse".into(),
                    });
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
        if let Some(m) = self.inbox.pop_front() {
            return Some(m);
        }
        if self.live && self.idle {
            // The next thing the user says; none left = the host goes away.
            return self.script.pop_front();
        }
        // Nothing to say until the core sends something: never resolve.
        std::future::pending().await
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

    #[test]
    fn browser_semantics() {
        let mut d = SimDesktop::default();
        let a = |k| Action::new(k);
        let click = |t: &str| a(ActionKind::Click { target: t.into() });
        d.apply(&a(ActionKind::OpenApp {
            name: "browser".into(),
        }))
        .unwrap();
        assert_eq!(d.app(), "Browser");
        let ui = d.ui();
        assert_eq!(ui[3].label, "README.md");
        assert_eq!(ui[3].id, "e4");
        d.apply(&click("e4")).unwrap(); // README.md
        assert_eq!(d.browser.path, "/README.md");
        assert_eq!(d.ui()[3].value.as_deref(), Some("# README.md"));
        // stale id from before navigating
        assert!(d.apply(&click("e2")).is_err());
        d.apply(&click("e22")).unwrap(); // Back
        assert_eq!(d.browser.path, "/");
        let mac = d.ui().into_iter().find(|e| e.label == "mac").unwrap();
        assert_eq!(mac.id, "e46");
        d.apply(&click(&mac.id)).unwrap();
        assert_eq!(d.browser.path, "/mac");
        d.apply(&a(ActionKind::Key {
            keys: "cmd+[".into(),
        }))
        .unwrap();
        d.apply(&a(ActionKind::Key {
            keys: "cmd+[".into(),
        }))
        .unwrap_err(); // empty back stack
        assert!(d.apply(&a(ActionKind::Type { text: "x".into() })).is_err());
        d.apply(&a(ActionKind::OpenApp {
            name: "Notes".into(),
        }))
        .unwrap();
        assert_eq!(d.ui()[0].label, "Untitled note");
        assert!(d
            .apply(&a(ActionKind::OpenApp {
                name: "Safari".into()
            }))
            .is_err());
    }
}
