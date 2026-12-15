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

/// Returns `Some(reason)` if `action` must be confirmed by the user first.
/// `ui` is the latest observation, used to resolve click targets to labels.
pub fn check(action: &Action, ui: &[Element]) -> Option<String> {
    if action.irreversible {
        return Some("model marked this action as irreversible".into());
    }
    match &action.kind {
        ActionKind::Click { target } => {
            let el = ui.iter().find(|e| &e.id == target)?;
            find_keyword(&el.label).map(|k| {
                format!(
                    "clicking \"{}\" ({}) looks irreversible (keyword \"{k}\")",
                    el.label, el.role
                )
            })
        }
        ActionKind::Type { text } => {
            // Typing itself is reversible, except a trailing newline that may
            // submit a form whose text asks for something risky.
            if text.ends_with('\n') {
                find_keyword(text).map(|k| format!("typed text submits \"{k}\""))
            } else {
                None
            }
        }
        ActionKind::Key { keys } => {
            let k = keys.to_lowercase().replace(' ', "");
            let destructive = [
                "cmd+delete",
                "cmd+backspace",
                "shift+cmd+delete",
                "cmd+shift+delete",
            ];
            destructive
                .iter()
                .any(|d| k == *d)
                .then(|| format!("key combo {keys} deletes items"))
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
        assert!(check(&click("nope"), &ui).is_none());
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
