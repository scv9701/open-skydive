//! Deterministic mock policy (docs/PROTOCOL.md "Mock LLM policy").

use serde_json::{json, Value};

pub const DEFAULT_TEXT: &str = "Hello from open-skydive";

/// Which rule fired (for logs/tests).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rule {
    Delete,
    Done,
    WriteAndSave,
    /// Switch to the app the task needs.
    OpenApp,
    /// Browser task: (naively) batch all remaining navigation steps.
    Navigate,
    /// Task mentions "stuck": click the same text field every turn, never done (loop-guard tests).
    Stuck,
}

/// Entry names of the simulated Browser tree (docs/PROTOCOL.md).
pub const BROWSER_NAMES: &[&str] = &[
    "README.md",
    "core",
    "mac",
    "docs",
    "scripts",
    "Cargo.toml",
    "crates",
    "Package.swift",
    "Sources",
    "ARCHITECTURE.md",
    "PROTOCOL.md",
    "RESEARCH.md",
    "e2e.sh",
    "run-local-llm.sh",
    "build-app.sh",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    Open(String),
    Back,
}

fn ascii_word(c: Option<char>) -> bool {
    c.is_some_and(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.')
}

/// Ordered navigation steps mentioned in a task (entry names => open, 뒤로/back/돌아가 => back).
pub fn browser_steps(task: &str) -> Vec<Step> {
    let lower = task.to_lowercase();
    let mut found: Vec<(usize, Step)> = Vec::new();
    for name in BROWSER_NAMES {
        let mut needles = vec![name.to_lowercase()];
        if let Some(stem) = name.strip_suffix(".md") {
            needles.push(stem.to_lowercase());
        }
        let mut taken: Vec<usize> = Vec::new();
        for n in needles {
            for (pos, _) in lower.match_indices(&n) {
                let before = lower[..pos].chars().next_back();
                let after = lower[pos + n.len()..].chars().next();
                // `README` must not also match inside `README.md` twice.
                let after_ok = !ascii_word(after)
                    || (after == Some('.')
                        && !n.contains('.')
                        && !lower[pos + n.len()..].starts_with(".md"));
                if !ascii_word(before) && after_ok && !taken.contains(&pos) {
                    taken.push(pos);
                    found.push((pos, Step::Open(name.to_string())));
                }
            }
        }
    }
    for kw in ["뒤로", "back", "돌아가"] {
        for (pos, _) in lower.match_indices(kw) {
            if !found
                .iter()
                .any(|(p, s)| *s == Step::Back && p.abs_diff(pos) < 12)
            {
                found.push((pos, Step::Back));
            }
        }
    }
    found.sort_by_key(|(p, _)| *p);
    found.into_iter().map(|(_, s)| s).collect()
}

/// Content of the last `<history>...</history>`.
pub fn last_history(text: &str) -> &str {
    let Some(start) = text.rfind("<history>").map(|i| i + "<history>".len()) else {
        return "";
    };
    let end = text[start..]
        .find("</history>")
        .map_or(text.len(), |i| i + start);
    &text[start..end]
}

fn is_browser_task(task: &str) -> bool {
    let l = task.to_lowercase();
    let notesy = quoted_text(task).is_some() || l.contains("메모") || l.contains("note");
    !notesy
        && (!browser_steps(task).is_empty()
            || ["폴더", "folder", "파일", "file", "열어", "open"]
                .iter()
                .any(|k| l.contains(k)))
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

/// Live mode (docs/LIVE.md): the newest `<said ...>text</said>` and the text after it.
pub fn last_said(text: &str) -> Option<(&str, &str)> {
    let start = text.rfind("<said ")?;
    let open_end = text[start..].find('>')? + start + 1;
    let close = text[open_end..].find("</said>")? + open_end;
    Some((&text[open_end..close], &text[close..]))
}

/// Live mode: result lines of `<results>` blocks in `text`, newline-joined (the v0.2 history format).
pub fn live_results(text: &str) -> String {
    let mut out = Vec::new();
    let mut rest = text;
    while let Some(i) = rest.find("<results>") {
        let body_start = i + "<results>".len();
        let end = rest[body_start..].find("</results>").map_or(rest.len(), |e| e + body_start);
        out.extend(rest[body_start..end].lines().map(str::trim).filter(|l| !l.is_empty()));
        rest = &rest[end..];
    }
    out.join("\n")
}

/// Live mode: the current UI, by replaying every `<screen>` (full) and `<changes>` (diff) in order.
pub fn live_ui(text: &str) -> Option<(String, Vec<Value>)> {
    let mut app = String::new();
    let mut ui: Vec<Value> = Vec::new();
    let mut found = false;
    let mut rest = text;
    loop {
        let s = rest.find("<screen app=\"");
        let c = rest.find("<changes app=\"");
        let (i, full) = match (s, c) {
            (Some(s), Some(c)) => (s.min(c), s < c),
            (Some(s), None) => (s, true),
            (None, Some(c)) => (c, false),
            (None, None) => break,
        };
        let tag = if full { "<screen app=\"" } else { "<changes app=\"" };
        let after = &rest[i + tag.len()..];
        let Some(q) = after.find('"') else { break };
        let block_app = &after[..q];
        let Some(gt) = after.find('>') else { break };
        let close = if full { "</screen>" } else { "</changes>" };
        let Some(end) = after[gt + 1..].find(close) else { break };
        let body = &after[gt + 1..gt + 1 + end];
        if full {
            if let Ok(v) = serde_json::from_str::<Vec<Value>>(body) {
                ui = v;
                app = block_app.to_string();
                found = true;
            }
        } else if found {
            for line in body.lines().map(str::trim) {
                if let Some(j) = line.strip_prefix("+ ") {
                    if let Ok(v) = serde_json::from_str::<Value>(j) {
                        ui.push(v);
                    }
                } else if let Some(j) = line.strip_prefix("~ ") {
                    if let Ok(v) = serde_json::from_str::<Value>(j) {
                        if let Some(e) = ui.iter_mut().find(|e| e["id"] == v["id"]) {
                            *e = v;
                        }
                    }
                } else if let Some(ids) = line.strip_prefix("- ") {
                    let gone: Vec<&str> = ids.split_whitespace().collect();
                    ui.retain(|e| !gone.contains(&e["id"].as_str().unwrap_or("")));
                }
            }
        }
        rest = &after[gt + 1 + end..];
    }
    found.then_some((app, ui))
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
    let live = last_said(prompt);
    let task = live.map(|(t, _)| t).or_else(|| last_task(prompt)).unwrap_or("");
    let (app, ui) = if live.is_some() {
        live_ui(prompt).unwrap_or_default()
    } else {
        last_ui(prompt).unwrap_or_default()
    };
    let history = match live {
        Some((_, after)) => live_results(after),
        None => last_history(prompt).to_string(),
    };
    let (rule, lines) = if is_browser_task(task) {
        browser(task, &app, &ui, &history)
    } else if !app.is_empty() && !app.eq_ignore_ascii_case("notes") {
        (
            Rule::OpenApp,
            vec![json!({"action":"open_app","name":"Notes"})],
        )
    } else if task.to_lowercase().contains("stuck") {
        let id = find_id(
            &ui,
            |e| matches!(s(e, "role"), "textfield" | "textarea"),
            "e2",
        );
        (Rule::Stuck, vec![json!({"action":"click","target":id})])
    } else {
        notes(task, &ui)
    };
    let mut out = String::new();
    for l in lines {
        out.push_str(&l.to_string());
        out.push('\n');
    }
    (rule, out)
}

fn browser(task: &str, app: &str, ui: &[Value], history: &str) -> (Rule, Vec<Value>) {
    if !app.eq_ignore_ascii_case("browser") {
        return (
            Rule::OpenApp,
            vec![json!({"action":"open_app","name":"Browser"})],
        );
    }
    let steps = browser_steps(task);
    let progress = history
        .lines()
        .filter(|l| l.contains("\"action\":\"click\"") && l.trim_end().ends_with("-> ok"))
        .count();
    if progress >= steps.len() {
        let path = ui
            .iter()
            .find(|e| s(e, "label") == "path")
            .map(|e| s(e, "value"))
            .unwrap_or("?");
        return (
            Rule::Done,
            vec![json!({"action":"done","summary":format!("Browser at {path}")})],
        );
    }
    let mut lines = Vec::new();
    for step in &steps[progress..] {
        let id = match step {
            Step::Back => ui.iter().find(|e| s(e, "label") == "Back"),
            Step::Open(name) => ui
                .iter()
                .find(|e| s(e, "role") == "link" && s(e, "label").eq_ignore_ascii_case(name)),
        };
        if let Some(e) = id {
            lines.push(json!({"action":"click","target":s(e, "id")}));
        }
    }
    if lines.is_empty() {
        lines.push(json!({"action":"ask","question":"I can't find the next item on this screen."}));
    }
    (Rule::Navigate, lines)
}

fn notes(task: &str, ui: &[Value]) -> (Rule, Vec<Value>) {
    let status = ui
        .iter()
        .find(|e| s(e, "label").eq_ignore_ascii_case("status"))
        .map(|e| s(e, "value").to_string())
        .unwrap_or_default();
    let task_l = task.to_lowercase();
    let wants_delete = task_l.contains("delete") || task.contains("삭제");

    let field_value = ui
        .iter()
        .find(|e| matches!(s(e, "role"), "textfield" | "textarea"))
        .map(|e| s(e, "value").to_string())
        .unwrap_or_default();
    let wanted = quoted_text(task).unwrap_or_else(|| DEFAULT_TEXT.to_string());
    let lines: Vec<Value>;
    let rule;
    if wants_delete && status != "deleted" {
        rule = Rule::Delete;
        let id = find_id(
            ui,
            |e| s(e, "label").to_lowercase().contains("delete"),
            "e4",
        );
        lines = vec![json!({"action":"click","target":id,"irreversible":true})];
    } else if (wants_delete && status == "deleted")
        || (!wants_delete && status == "saved" && field_value.contains(&wanted))
    {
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
            ui,
            |e| matches!(s(e, "role"), "textfield" | "textarea") || s(e, "label") == "Note body",
            "e2",
        );
        let save = find_id(ui, |e| s(e, "label").eq_ignore_ascii_case("save"), "e3");
        lines = vec![
            json!({"action":"click","target":field}),
            json!({"action":"type","text":wanted}),
            json!({"action":"click","target":save}),
        ];
    }
    (rule, lines)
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
    fn browser_steps_and_policy() {
        use Step::*;
        assert_eq!(
            browser_steps("README 열고 뒤로 가서 mac 폴더 열어줘"),
            vec![Open("README.md".into()), Back, Open("mac".into())]
        );
        assert_eq!(
            browser_steps("open README.md"),
            vec![Open("README.md".into())]
        );
        assert_eq!(browser_steps("scroll a bit"), vec![]);
        // not in the browser yet
        let p = "<task>README 열어줘</task>\n<ui app=\"Notes\">[]</ui>\n<history></history>";
        assert_eq!(respond(p).0, Rule::OpenApp);
        let root = json!([
            {"id":"e1","role":"window","label":"open-skydive — /"},
            {"id":"e2","role":"button","label":"Back"},
            {"id":"e3","role":"statictext","label":"path","value":"/"},
            {"id":"e4","role":"link","label":"README.md"},
            {"id":"e6","role":"link","label":"mac"}
        ]);
        let p = format!("<task>README 열고 뒤로 가서 mac 폴더 열어줘</task>\n<ui app=\"Browser\">{root}</ui>\n<history></history>");
        let (r, out) = respond(&p);
        assert_eq!(r, Rule::Navigate);
        // naive batch of all three steps
        assert_eq!(lines(&out).len(), 3);
        let h = "{\"action\":\"click\",\"target\":\"e4\"} -> ok\n{\"action\":\"click\",\"target\":\"e22\"} -> ok\n{\"action\":\"click\",\"target\":\"e46\"} -> ok";
        let p = format!("<task>README 열고 뒤로 가서 mac 폴더 열어줘</task>\n<ui app=\"Browser\">{root}</ui>\n<history>{h}</history>");
        assert_eq!(respond(&p).0, Rule::Done);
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
