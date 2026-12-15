//! Deterministic mock policy (docs/PROTOCOL.md "Mock LLM policy").

use serde_json::{json, Value};

pub const DEFAULT_TEXT: &str = "Hello from open-skydive";

/// Which rule fired (for logs/tests).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rule {
    Delete,
    Done,
    WriteAndSave,
}

/// Concatenate all text content of an OpenAI or Anthropic request body, in order.
pub fn request_text(body: &Value) -> String {
    fn content_text(c: &Value, out: &mut String) {
        match c {
            Value::String(s) => {
                out.push_str(s);
                out.push('\n');
            }
            Value::Array(parts) => {
                for p in parts {
                    if let Some(t) = p.get("text").and_then(Value::as_str) {
                        out.push_str(t);
                        out.push('\n');
                    }
                }
            }
            _ => {}
        }
    }
    let mut out = String::new();
    if let Some(sys) = body.get("system") {
        content_text(sys, &mut out);
    }
    if let Some(msgs) = body.get("messages").and_then(Value::as_array) {
        for m in msgs {
            if let Some(c) = m.get("content") {
                content_text(c, &mut out);
            }
        }
    }
    out
}

/// Content of the last `<task>...</task>`.
pub fn last_task(text: &str) -> Option<&str> {
    let start = text.rfind("<task>")? + "<task>".len();
    let end = text[start..].find("</task>")? + start;
    Some(&text[start..end])
}

/// (app, elements) from the last `<ui app="...">[...]</ui>`.
pub fn last_ui(text: &str) -> Option<(String, Vec<Value>)> {
    let start = text.rfind("<ui")?;
    let tag_end = text[start..].find('>')? + start;
    let tag = &text[start..tag_end];
    let app = tag
        .split("app=\"")
        .nth(1)
        .and_then(|s| s.split('"').next())
        .unwrap_or("")
        .to_string();
    let body_start = tag_end + 1;
    let body_end = text[body_start..].find("</ui>")? + body_start;
    let ui: Vec<Value> = serde_json::from_str(text[body_start..body_end].trim()).ok()?;
    Some((app, ui))
}

/// The last quoted span in the task: '…', "…", “…” or 「…」.
pub fn quoted_text(task: &str) -> Option<String> {
    let chars: Vec<(usize, char)> = task.char_indices().collect();
    let mut best: Option<(usize, String)> = None;
    for (open, close) in [('\'', '\''), ('"', '"'), ('“', '”'), ('「', '」')] {
        let mut i = 0;
        while i < chars.len() {
            let (pos, c) = chars[i];
            // An ASCII apostrophe glued to a word ("don't") does not open a quote.
            let glued = open == '\'' && i > 0 && chars[i - 1].1.is_alphanumeric();
            if c == open && !glued {
                if let Some(j) = (i + 1..chars.len()).find(|&j| chars[j].1 == close) {
                    let inner: String = chars[i + 1..j].iter().map(|(_, c)| c).collect();
                    if !inner.trim().is_empty() && best.as_ref().is_none_or(|(p, _)| pos > *p) {
                        best = Some((pos, inner));
                    }
                    i = j + 1;
                    continue;
                }
            }
            i += 1;
        }
    }
    best.map(|(_, s)| s)
}

fn s<'a>(v: &'a Value, k: &str) -> &'a str {
    v.get(k).and_then(Value::as_str).unwrap_or("")
}

fn find_id(ui: &[Value], pred: impl Fn(&Value) -> bool, fallback: &str) -> String {
    ui.iter()
        .find(|e| pred(e))
        .map(|e| s(e, "id").to_string())
        .unwrap_or_else(|| fallback.to_string())
}

/// Compute the response text (JSON action lines, newline-terminated) for a
/// prompt containing the core's framing.
pub fn respond(prompt: &str) -> (Rule, String) {
    let task = last_task(prompt).unwrap_or("");
    let ui = last_ui(prompt).map(|(_, ui)| ui).unwrap_or_default();
    let status = ui
        .iter()
        .find(|e| s(e, "label").eq_ignore_ascii_case("status"))
        .map(|e| s(e, "value").to_string())
        .unwrap_or_default();
    let task_l = task.to_lowercase();
    let wants_delete = task_l.contains("delete") || task.contains("삭제");

    let lines: Vec<Value>;
    let rule;
    if wants_delete && status != "deleted" {
        rule = Rule::Delete;
        let id = find_id(
            &ui,
            |e| s(e, "label").to_lowercase().contains("delete"),
            "e4",
        );
        lines = vec![json!({"action":"click","target":id,"irreversible":true})];
    } else if status == "saved" || status == "deleted" {
        rule = Rule::Done;
        let summary = if status == "saved" {
            let text = ui
                .iter()
                .find(|e| matches!(s(e, "role"), "textfield" | "textarea"))
                .map(|e| s(e, "value"))
                .unwrap_or("");
            format!("Saved the note: {text}")
        } else {
            "Deleted the note.".to_string()
        };
        lines = vec![json!({"action":"done","summary":summary})];
    } else {
        rule = Rule::WriteAndSave;
        let field = find_id(
            &ui,
            |e| matches!(s(e, "role"), "textfield" | "textarea") || s(e, "label") == "Note body",
            "e2",
        );
        let save = find_id(&ui, |e| s(e, "label").eq_ignore_ascii_case("save"), "e3");
        let text = quoted_text(task).unwrap_or_else(|| DEFAULT_TEXT.to_string());
        lines = vec![
            json!({"action":"click","target":field}),
            json!({"action":"type","text":text}),
            json!({"action":"click","target":save}),
        ];
    }
    let mut out = String::new();
    for l in lines {
        out.push_str(&l.to_string());
        out.push('\n');
    }
    (rule, out)
}

/// Split into chunks of 4..=8 chars (deterministic), never inside a char.
pub fn chunk_text(text: &str) -> Vec<String> {
    const SIZES: [usize; 5] = [4, 6, 8, 5, 7];
    let chars: Vec<char> = text.chars().collect();
    let mut out = Vec::new();
    let (mut i, mut k) = (0, 0);
    while i < chars.len() {
        let n = SIZES[k % SIZES.len()].min(chars.len() - i);
        out.push(chars[i..i + n].iter().collect());
        i += n;
        k += 1;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn prompt(task: &str, status: &str, text: &str) -> String {
        let ui = json!([
            {"id":"e1","role":"window","label":"Untitled note"},
            {"id":"e2","role":"textfield","label":"Note body","value":text},
            {"id":"e3","role":"button","label":"Save"},
            {"id":"e4","role":"button","label":"Delete note"},
            {"id":"e5","role":"statictext","label":"status","value":status}
        ]);
        // An older, stale framing first: the mock must use the LAST one.
        format!(
            "<task>old 'nope'</task><ui app=\"X\">[]</ui>\n<task>{task}</task>\n<ui app=\"Notes\">{ui}</ui>\n<history></history>"
        )
    }

    fn lines(out: &str) -> Vec<Value> {
        out.lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect()
    }

    #[test]
    fn write_and_save_with_quotes() {
        let (r, out) = respond(&prompt(
            "메모에 '안녕 Skydive' 라고 쓰고 저장해줘",
            "unsaved",
            "",
        ));
        assert_eq!(r, Rule::WriteAndSave);
        let l = lines(&out);
        assert_eq!(l.len(), 3);
        assert_eq!(l[0], json!({"action":"click","target":"e2"}));
        assert_eq!(l[1], json!({"action":"type","text":"안녕 Skydive"}));
        assert_eq!(l[2], json!({"action":"click","target":"e3"}));
    }

    #[test]
    fn quote_styles_and_default() {
        assert_eq!(
            quoted_text("write \"hi there\" now").as_deref(),
            Some("hi there")
        );
        assert_eq!(quoted_text("write “curly” now").as_deref(), Some("curly"));
        assert_eq!(quoted_text("「일본식」 써줘").as_deref(), Some("일본식"));
        assert_eq!(quoted_text("don't write 'x' ok").as_deref(), Some("x"));
        assert_eq!(
            quoted_text("write 'A'\nUser correction: no, write 'B'").as_deref(),
            Some("B")
        );
        assert_eq!(quoted_text("no quotes"), None);
        let (_, out) = respond(&prompt("write a note", "unsaved", ""));
        assert_eq!(lines(&out)[1]["text"], DEFAULT_TEXT);
    }

    #[test]
    fn delete_then_done() {
        let (r, out) = respond(&prompt("메모 삭제해줘", "saved", "x"));
        assert_eq!(r, Rule::Delete);
        assert_eq!(
            lines(&out),
            vec![json!({"action":"click","target":"e4","irreversible":true})]
        );
        let (r, out) = respond(&prompt("Delete the note", "deleted", ""));
        assert_eq!(r, Rule::Done);
        assert_eq!(lines(&out)[0]["action"], "done");
        let (r, out) = respond(&prompt("write 'x'", "saved", "x"));
        assert_eq!(r, Rule::Done);
        assert!(lines(&out)[0]["summary"].as_str().unwrap().contains('x'));
    }

    #[test]
    fn request_text_both_apis() {
        let oa = json!({"messages":[{"role":"system","content":"S"},{"role":"user","content":[{"type":"text","text":"<task>t</task>"},{"type":"image_url"}]}]});
        assert_eq!(last_task(&request_text(&oa)), Some("t"));
        let an = json!({"system":"S","messages":[{"role":"user","content":"<task>u</task>"}]});
        assert_eq!(last_task(&request_text(&an)), Some("u"));
    }

    #[test]
    fn chunks_reassemble() {
        let t = "{\"action\":\"type\",\"text\":\"안녕 Skydive\"}\n";
        let c = chunk_text(t);
        assert_eq!(c.concat(), t);
        assert!(c.iter().all(|x| (1..=8).contains(&x.chars().count())));
    }
}
