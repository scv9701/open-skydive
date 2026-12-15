//! Incremental action parser.
//!
//! Feed it raw text deltas from the LLM stream; it yields each complete JSON
//! action object as soon as its balanced closing brace arrives (which is never
//! later than the newline ending a one-object-per-line action). Prose, code
//! fences and malformed objects are skipped.

use crate::protocol::Action;

#[derive(Debug, Default)]
pub struct ActionParser {
    /// Text of the object currently being captured (starts with `{`).
    buf: String,
    depth: u32,
    in_string: bool,
    escape: bool,
    /// Seen a non-whitespace char after the opening brace.
    seen_body: bool,
    /// Count of skipped (non-action) JSON-looking objects, for diagnostics.
    pub skipped: u32,
}

impl ActionParser {
    pub fn new() -> Self {
        Self::default()
    }

    /// Feed a text delta, returning every action completed by it (in order).
    pub fn feed(&mut self, chunk: &str) -> Vec<Action> {
        let mut out = Vec::new();
        for ch in chunk.chars() {
            self.push_char(ch, &mut out);
        }
        out
    }

    /// End of stream: an unterminated object is discarded.
    pub fn finish(&mut self) {
        self.reset();
    }

    fn reset(&mut self) {
        self.buf.clear();
        self.depth = 0;
        self.in_string = false;
        self.escape = false;
        self.seen_body = false;
    }

    fn push_char(&mut self, ch: char, out: &mut Vec<Action>) {
        if self.depth == 0 {
            if ch == '{' {
                self.buf.push(ch);
                self.depth = 1;
            }
            return;
        }
        // Inside an object candidate.
        if !self.seen_body && !ch.is_whitespace() {
            self.seen_body = true;
            if ch != '"' && ch != '}' {
                // `{` followed by something that is not a JSON key: prose like
                // "{the plan}". Abandon, and re-scan this char from outside.
                self.reset();
                self.push_char(ch, out);
                return;
            }
        }
        self.buf.push(ch);
        if self.in_string {
            if self.escape {
                self.escape = false;
            } else if ch == '\\' {
                self.escape = true;
            } else if ch == '"' {
                self.in_string = false;
            }
            return;
        }
        match ch {
            '"' => self.in_string = true,
            '{' => self.depth += 1,
            '}' => {
                self.depth -= 1;
                if self.depth == 0 {
                    match serde_json::from_str::<Action>(&self.buf) {
                        Ok(a) => out.push(a),
                        Err(_) => self.skipped += 1,
                    }
                    self.reset();
                }
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::ActionKind;

    const STREAM: &str = "Sure! Here is the plan {the gist}:\n```json\n{\"action\":\"click\",\"target\":\"e2\"}\n{\"action\":\"type\",\"text\":\"say \\\"hi\\\" {not a brace} 안녕 Skydive\"}\n{\"action\":\"click\",\"target\":\"e3\",\"irreversible\":false}\n{\"foo\":1}\n```\n{ \"action\" : \"done\", \"summary\": \"ok}\" }";

    fn expected() -> Vec<ActionKind> {
        vec![
            ActionKind::Click {
                target: "e2".into(),
            },
            ActionKind::Type {
                text: "say \"hi\" {not a brace} 안녕 Skydive".into(),
            },
            ActionKind::Click {
                target: "e3".into(),
            },
            ActionKind::Done {
                summary: "ok}".into(),
            },
        ]
    }

    fn run(chunks: &[&str]) -> Vec<ActionKind> {
        let mut p = ActionParser::new();
        let mut got = Vec::new();
        for c in chunks {
            got.extend(p.feed(c).into_iter().map(|a| a.kind));
        }
        got
    }

    #[test]
    fn whole_stream() {
        assert_eq!(run(&[STREAM]), expected());
    }

    #[test]
    fn every_chunk_size_and_offset() {
        let chars: Vec<char> = STREAM.chars().collect();
        for size in 1..=chars.len().min(40) {
            for offset in 0..size {
                let mut chunks: Vec<String> = Vec::new();
                let first: String = chars[..offset.min(chars.len())].iter().collect();
                chunks.push(first);
                for c in chars[offset.min(chars.len())..].chunks(size) {
                    chunks.push(c.iter().collect());
                }
                let refs: Vec<&str> = chunks.iter().map(String::as_str).collect();
                assert_eq!(run(&refs), expected(), "size={size} offset={offset}");
            }
        }
    }

    #[test]
    fn yields_at_closing_brace_before_newline() {
        let mut p = ActionParser::new();
        assert!(p.feed("{\"action\":\"key\",\"keys\":\"cmd+s\"").is_empty());
        let got = p.feed("}");
        assert_eq!(got.len(), 1);
        assert!(p.feed("\n").is_empty());
    }

    #[test]
    fn skips_garbage_and_counts() {
        let mut p = ActionParser::new();
        assert!(p.feed("{\"action\":\"fly\"}\nnot json {x} {}\n").is_empty());
        assert_eq!(p.skipped, 2);
        let got = p.feed("{\"action\":\"wait\",\"ms\":5}");
        assert_eq!(got[0].kind, ActionKind::Wait { ms: 5 });
    }
}
