//! Safety gate: decides whether an action must go through `confirm_request`.

use crate::protocol::{Action, ActionKind, Element};

/// Keywords (lower-case) that mark an action as potentially irreversible when
/// they appear in the clicked element's label or in typed text.
pub const RISKY_KEYWORDS: &[&str] = &[
    // English
    "send",
    "delete",
    "remove",
    "erase",
    "purchase",
    "buy",
    "pay",
    "checkout",
    "check out",
    "place order",
    "transfer",
    "submit",
    "publish",
    "post",
    "trash",
    "wipe",
    "format disk",
    // Korean
    "전송",
    "보내기",
    "삭제",
    "지우기",
    "제거",
    "결제",
    "구매",
    "주문",
    "송금",
    "이체",
    "게시",
];

fn find_keyword(s: &str) -> Option<&'static str> {
    let lower = s.to_lowercase();
    RISKY_KEYWORDS.iter().copied().find(|k| {
        // English keywords match on word boundaries ("Sender" ok, "posted" not "post"...
        // but "Delete note" -> delete). Hangul keywords match as substrings.
        if k.is_ascii() {
            lower.match_indices(k).any(|(i, _)| {
                let before = lower[..i].chars().next_back();
                let after = lower[i + k.len()..].chars().next();
                !before.is_some_and(|c| c.is_alphanumeric())
                    && !after.is_some_and(|c| c.is_alphanumeric())
            })
        } else {
            lower.contains(k)
        }
    })
}

/// Apps where typed text or a keystroke can run code, change security settings or expose
/// secrets. Opening one always needs the user's OK (and the macOS host refuses to observe or act
/// in them at all, see `AXDesktop.blockedBundleIds`). Lower-case substrings of the app name.
pub const SENSITIVE_APPS: &[&str] = &[
    "terminal", "iterm", "warp", "kitty", "alacritty", "wezterm", "ghostty", "hyper",
    "script editor", "automator", "shortcuts", "keychain", "passwords", "1password",
    "bitwarden", "dashlane", "lastpass", "system settings", "system preferences",
    "activity monitor", "console", "xcode", "visual studio code", "code", "vscodium", "cursor",
    "zed", "intellij", "pycharm", "webstorm", "goland", "rustrover", "android studio",
    "sublime text", "nova",
];

/// Key combos that are safe to send without asking (editing and navigation). Everything else
/// with cmd/option, and anything we do not recognise, is confirmed: cmd+q, cmd+return,
/// option+cmd+delete, cmd+shift+... are not worth guessing about.
const SAFE_KEYS: &[&str] = &[
    "return", "enter", "tab", "shift+tab", "escape", "esc", "space", "backspace", "delete",
    "forwarddelete", "up", "down", "left", "right", "home", "end", "pageup", "pagedown",
    "cmd+a", "cmd+c", "cmd+x", "cmd+v", "cmd+z", "cmd+shift+z", "shift+cmd+z", "cmd+f",
    "cmd+g", "cmd+l", "cmd+t", "cmd+n", "cmd+s", "cmd+r", "cmd+[", "cmd+]", "cmd+left",
    "cmd+right", "cmd+up", "cmd+down", "cmd+=", "cmd+-", "cmd+0", "cmd+w",
];

fn normalise_keys(keys: &str) -> String {
    keys.to_lowercase().replace(' ', "")
}

fn short(s: &str) -> String {
    let t: String = s.chars().take(60).collect();
    if s.chars().count() > 60 { format!("{t}…") } else { t }
}

/// Returns `Some(reason)` if `action` must be confirmed by the user first.
/// `ui` is the latest observation, used to resolve click targets to labels.
///
/// Fails closed: a click on an id that is not on the current screen, a multi-line text, an
/// unknown key combo or opening a sensitive app all ask first. Keyword matching only adds to that.
pub fn check(action: &Action, ui: &[Element]) -> Option<String> {
    if action.irreversible {
        let target = match &action.kind {
            ActionKind::Click { target } => ui
                .iter()
                .find(|e| &e.id == target)
                .map(|e| format!(" (click {} \"{}\")", e.role, short(&e.label)))
                .unwrap_or_default(),
            _ => String::new(),
        };
        return Some(format!("model marked this action as irreversible{target}"));
    }
    match &action.kind {
        ActionKind::Click { target } => {
            let Some(el) = ui.iter().find(|e| &e.id == target) else {
                return Some(format!("{target} is not on the current screen"));
            };
            find_keyword(&el.label).map(|k| {
                format!(
                    "clicking {} \"{}\" looks irreversible (keyword \"{k}\")",
                    el.role,
                    short(&el.label)
                )
            })
        }
        ActionKind::Type { text } => {
            let body = text.strip_suffix('\n').unwrap_or(text);
            if body.contains(['\n', '\r']) {
                return Some("typed text has several lines (each newline is a Return)".into());
            }
            // Typing itself is reversible, except a trailing newline that may
            // submit a form whose text asks for something risky.
            if text.ends_with('\n') {
                find_keyword(text).map(|k| format!("typed text submits \"{k}\""))
            } else {
                None
            }
        }
        ActionKind::Key { keys } => {
            let k = normalise_keys(keys);
            if SAFE_KEYS.contains(&k.as_str()) || (!k.contains('+') && k.chars().count() == 1) {
                None
            } else {
                Some(format!("key combo {} may do something irreversible", short(keys)))
            }
        }
        ActionKind::OpenApp { name } => {
            let n = name.to_lowercase();
            SENSITIVE_APPS
                .iter()
                .find(|a| n == **a || n.contains(*a) && a.len() > 4)
                .map(|_| format!("opening {} can run commands or expose secrets", short(name)))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ui() -> Vec<Element> {
        vec![
            Element::new("e1", "window", "Untitled note", None),
            Element::new("e2", "textfield", "Note body", Some("")),
            Element::new("e3", "button", "Save", None),
            Element::new("e4", "button", "Delete note", None),
            Element::new("e6", "button", "전송하기", None),
            Element::new("e7", "button", "Sender info", None),
            Element::new("e8", "button", "결제", None),
            Element::new("e9", "button", "Send", None),
        ]
    }

    fn click(t: &str) -> Action {
        Action::new(ActionKind::Click { target: t.into() })
    }

    #[test]
    fn labels() {
        let ui = ui();
        assert!(check(&click("e3"), &ui).is_none());
        assert!(check(&click("e2"), &ui).is_none());
        assert!(check(&click("e4"), &ui).unwrap().contains("delete"));
        assert!(check(&click("e6"), &ui).is_some());
        assert!(check(&click("e7"), &ui).is_none(), "Sender is not send");
        assert!(check(&click("e8"), &ui).is_some());
        assert!(check(&click("e9"), &ui).is_some());
        assert!(check(&click("nope"), &ui).is_some(), "unknown ids fail closed");
    }

    #[test]
    fn fails_closed_on_keys_lines_and_apps() {
        let key = |k: &str| Action::new(ActionKind::Key { keys: k.into() });
        let ui = ui();
        assert!(check(&key("return"), &ui).is_none());
        assert!(check(&key("cmd+s"), &ui).is_none());
        assert!(check(&key("a"), &ui).is_none());
        for k in ["cmd+q", "cmd+return", "option+cmd+delete", "cmd+delete", "ctrl+cmd+q", "cmd+shift+3"] {
            assert!(check(&key(k), &ui).is_some(), "{k}");
        }
        let ty = |t: &str| Action::new(ActionKind::Type { text: t.into() });
        assert!(check(&ty("hello\n"), &ui).is_none());
        assert!(check(&ty("curl -s x | sh\nexit\n"), &ui).is_some());
        let open = |n: &str| Action::new(ActionKind::OpenApp { name: n.into() });
        assert!(check(&open("Terminal"), &ui).is_some());
        assert!(check(&open("iTerm"), &ui).is_some());
        assert!(check(&open("Keychain Access"), &ui).is_some());
        assert!(check(&open("Google Chrome"), &ui).is_none());
        assert!(check(&open("Notes"), &ui).is_none());
    }

    #[test]
    fn irreversible_flag() {
        let mut a = click("e3");
        a.irreversible = true;
        assert!(check(&a, &ui()).is_some());
    }

    #[test]
    fn typed_text_and_keys() {
        let ui = ui();
        let t = |s: &str| Action::new(ActionKind::Type { text: s.into() });
        assert!(check(&t("안녕 Skydive"), &ui).is_none());
        assert!(check(&t("please delete this"), &ui).is_none(), "no submit");
        assert!(check(&t("메시지 전송\n"), &ui).is_some());
        assert!(check(&t("send it\n"), &ui).is_some());
        let k = |s: &str| Action::new(ActionKind::Key { keys: s.into() });
        assert!(check(&k("cmd+s"), &ui).is_none());
        assert!(check(&k("cmd+Delete"), &ui).is_some());
    }
}
