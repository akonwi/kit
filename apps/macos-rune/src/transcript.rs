//! Turns a session's recorded messages into the rows the transcript draws.
//!
//! A message the person sent is one row, assistant prose is one row, and a
//! run of consecutive tool calls is one batch row whose calls carry the title,
//! chip and facts the Swift apps give them (`ToolPresentation` in KitShared).
//! Tool results fold into their call rather than drawing as messages.

use std::collections::HashMap;

use rune::Icon;
use serde_json::Value;

use crate::icons;
use crate::models::TranscriptMessage;

/// Batches of more calls than this start closed, as in the Swift apps.
pub const COLLAPSE_THRESHOLD: usize = 5;

pub enum Row {
    User {
        id: String,
        text: String,
    },
    Prose {
        id: String,
        text: String,
    },
    Tools {
        id: String,
        items: Vec<ToolItem>,
    },
    /// A message the server added to the model's context: a peer message, a
    /// summary, a background task's result.
    Context {
        id: String,
        title: &'static str,
        summary: String,
    },
    Error {
        id: String,
        text: String,
    },
}

impl Row {
    pub fn id(&self) -> &str {
        match self {
            Row::User { id, .. }
            | Row::Prose { id, .. }
            | Row::Tools { id, .. }
            | Row::Context { id, .. }
            | Row::Error { id, .. } => id,
        }
    }
}

pub enum ToolItem {
    /// The model's reasoning before a call.
    Thinking(String),
    Call(ToolCall),
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Tone {
    Muted,
    Text,
    Success,
    Danger,
}

#[derive(Clone, PartialEq, Debug)]
pub struct Fact {
    pub text: String,
    pub tone: Tone,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Status {
    Running,
    Done,
    Failed,
    /// The turn ended before the call ran.
    NotRun,
}

pub struct ToolCall {
    pub id: String,
    pub icon: &'static Icon,
    pub title: String,
    pub chip: Option<String>,
    /// A chip that leads with a path keeps its end when it is cut.
    pub chip_is_path: bool,
    pub facts: Vec<Fact>,
    pub status: Status,
    /// The file the chip opens.
    pub file: Option<String>,
    /// The first line a read asked for.
    pub start_line: usize,
    /// The start of the call's recorded output, for its detail.
    pub output: String,
}

/// The most of a call's output its detail keeps.
const OUTPUT_LIMIT: usize = 6000;

/// Builds the transcript's rows. `servers` are the session's MCP server
/// names, and `active` is whether a turn is running, so a call without a
/// result is still running rather than never run.
pub fn rows(messages: &[TranscriptMessage], servers: &[String], active: bool) -> Vec<Row> {
    let mut out: Vec<Row> = Vec::new();
    // The open batch, and where each of its calls is: call id -> item index.
    let mut batch: Option<(String, Vec<ToolItem>)> = None;
    let mut calls: HashMap<String, usize> = HashMap::new();
    let mut thinking: Option<String> = None;

    fn flush(
        out: &mut Vec<Row>,
        batch: &mut Option<(String, Vec<ToolItem>)>,
        calls: &mut HashMap<String, usize>,
    ) {
        if let Some((id, items)) = batch.take() {
            out.push(Row::Tools { id, items });
        }
        calls.clear();
    }

    for message in messages {
        match message.role.as_str() {
            "user" => {
                flush(&mut out, &mut batch, &mut calls);
                thinking = None;
                let text = message.text();
                if !text.trim().is_empty() {
                    out.push(Row::User {
                        id: message.id.clone(),
                        text,
                    });
                }
            }
            "context" => {
                flush(&mut out, &mut batch, &mut calls);
                let text = message.text();
                let (title, summary) = context_summary(&text);
                out.push(Row::Context {
                    id: message.id.clone(),
                    title,
                    summary,
                });
            }
            "tool" => {
                let Some(call_id) = message.tool_call_id.as_deref() else {
                    continue;
                };
                let Some((_, items)) = batch.as_mut() else {
                    continue;
                };
                let Some(&index) = calls.get(call_id) else {
                    continue;
                };
                if let Some(ToolItem::Call(call)) = items.get_mut(index) {
                    finish(call, message);
                }
            }
            _ => {
                for (index, block) in message.content.iter().enumerate() {
                    match block.get("kind").and_then(Value::as_str) {
                        Some("thinking") => {
                            if let Some(text) = block.get("text").and_then(Value::as_str) {
                                if !text.trim().is_empty() {
                                    thinking = Some(text.to_owned());
                                }
                            }
                        }
                        Some("text") => {
                            let Some(text) = block.get("text").and_then(Value::as_str) else {
                                continue;
                            };
                            if text.trim().is_empty() {
                                continue;
                            }
                            flush(&mut out, &mut batch, &mut calls);
                            thinking = None;
                            out.push(Row::Prose {
                                id: format!("{}:{index}", message.id),
                                text: text.to_owned(),
                            });
                        }
                        Some("toolCall") => {
                            let id = block
                                .get("toolCallId")
                                .and_then(Value::as_str)
                                .unwrap_or_default()
                                .to_owned();
                            let name = block
                                .get("toolName")
                                .and_then(Value::as_str)
                                .unwrap_or("tool");
                            let arguments =
                                block.get("arguments").and_then(Value::as_str).unwrap_or("");
                            let (_, items) = batch.get_or_insert_with(|| {
                                (format!("{}:{index}", message.id), Vec::new())
                            });
                            if let Some(text) = thinking.take() {
                                items.push(ToolItem::Thinking(text));
                            }
                            calls.insert(id.clone(), items.len());
                            items.push(ToolItem::Call(present(id, name, arguments, servers)));
                        }
                        _ => {}
                    }
                }
                if let Some(error) = message.error_message.as_deref().filter(|e| !e.is_empty()) {
                    flush(&mut out, &mut batch, &mut calls);
                    out.push(Row::Error {
                        id: format!("{}:error", message.id),
                        text: error.to_owned(),
                    });
                }
            }
        }
    }
    flush(&mut out, &mut batch, &mut calls);
    if !active {
        for row in &mut out {
            if let Row::Tools { items, .. } = row {
                for item in items {
                    if let ToolItem::Call(call) = item {
                        if call.status == Status::Running {
                            call.status = Status::NotRun;
                        }
                    }
                }
            }
        }
    }
    out
}

/// How many of a batch's items are calls.
pub fn call_count(items: &[ToolItem]) -> usize {
    items
        .iter()
        .filter(|i| matches!(i, ToolItem::Call(_)))
        .count()
}

pub fn failure_count(items: &[ToolItem]) -> usize {
    items
        .iter()
        .filter(|i| matches!(i, ToolItem::Call(c) if c.status == Status::Failed))
        .count()
}

fn context_summary(text: &str) -> (&'static str, String) {
    let trimmed = text.trim_start();
    let title = if trimmed.starts_with("[peer_message") {
        "Peer message"
    } else if trimmed.starts_with("[context summary") {
        "Summary"
    } else if trimmed.starts_with("[task_result") {
        "Task result"
    } else {
        "Context"
    };
    let body = trimmed
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !(line.starts_with('[') && line.ends_with(']')))
        .unwrap_or("");
    (title, one_line(body, 240))
}

fn object(text: &str) -> serde_json::Map<String, Value> {
    serde_json::from_str::<Value>(text)
        .ok()
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

fn present(id: String, name: &str, arguments: &str, servers: &[String]) -> ToolCall {
    let args = object(arguments);
    let text = |key: &str| -> Option<String> {
        args.get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(str::to_owned)
    };
    let kind = name.to_lowercase();
    let action = args.get("action").and_then(Value::as_str).unwrap_or("");
    let fallback = || -> Option<String> {
        for key in ["command", "path", "agent", "url", "query", "name"] {
            if let Some(value) = text(key) {
                return Some(one_line(&value, 400));
            }
        }
        let raw = arguments.split_whitespace().collect::<Vec<_>>().join(" ");
        if raw.is_empty() || raw == "{}" {
            None
        } else {
            Some(one_line(&raw, 400))
        }
    };
    let server = servers.iter().find(|s| mcp_tool_name(s) == name);
    let plugin = if server.is_none() {
        name.split_once("__")
            .filter(|(p, t)| !p.is_empty() && !t.is_empty())
    } else {
        None
    };
    let bash = matches!(kind.as_str(), "bash" | "shell" | "exec" | "exec_command");

    let mut chip_is_path = false;
    let mut file = None;
    let mut start_line = 1;
    let (icon, title, chip): (&'static Icon, String, Option<String>) = if let Some(server) = server
    {
        let title = match action {
            "list" => format!("List {server}"),
            "search" => format!("Search {server}"),
            "describe" => format!("Describe {server}"),
            "call" => format!("Call {server}"),
            "resources" => format!("List {server} resources"),
            "read" => format!("Read {server}"),
            "subscribe" => format!("Subscribe to {server}"),
            "unsubscribe" => format!("Unsubscribe from {server}"),
            "logout" => format!("Log out of {server}"),
            _ => server.clone(),
        };
        let chip = match action {
            "search" | "resources" => text("query"),
            "describe" | "call" => text("tool"),
            "read" | "subscribe" | "unsubscribe" => text("uri"),
            "list" | "logout" => None,
            _ => fallback(),
        };
        (&icons::PLUGS_CONNECTED, title, chip)
    } else if bash {
        let command = text("command").or_else(|| text("cmd")).unwrap_or_default();
        (
            &icons::TERMINAL_WINDOW,
            "Run command".into(),
            Some(one_line(&command, 400)).filter(|c| !c.is_empty()),
        )
    } else {
        match kind.as_str() {
            "read" => {
                chip_is_path = true;
                file = text("path");
                start_line = args
                    .get("offset")
                    .and_then(Value::as_u64)
                    .unwrap_or(1)
                    .max(1) as usize;
                (&icons::FILE, "Read file".into(), text("path"))
            }
            "write" => {
                chip_is_path = true;
                file = text("path");
                let title = match args.get("content").and_then(Value::as_str) {
                    Some(content) => format!("Write {}", line_label(content.lines().count())),
                    None => "Write file".into(),
                };
                (&icons::FILE_PLUS, title, text("path").or_else(fallback))
            }
            "edit" => {
                chip_is_path = true;
                file = text("path");
                let title = match edits(&args).len() {
                    0 => "Edit file".into(),
                    1 => "Edit 1 section".into(),
                    n => format!("Edit {n} sections"),
                };
                (&icons::PENCIL_SIMPLE, title, text("path").or_else(fallback))
            }
            "grep" | "search" => {
                let scope = text("path").unwrap_or_else(|| ".".into());
                let chip = text("pattern")
                    .map(|p| format!("{p} in {scope}"))
                    .unwrap_or(scope);
                (&icons::MAGNIFYING_GLASS, "Search".into(), Some(chip))
            }
            "find" | "glob" => {
                let scope = text("path").unwrap_or_else(|| ".".into());
                let chip = text("pattern")
                    .map(|p| format!("{p} in {scope}"))
                    .unwrap_or(scope);
                (&icons::FILES, "Find files".into(), Some(chip))
            }
            "ls" => {
                chip_is_path = true;
                (
                    &icons::FOLDER,
                    "List directory".into(),
                    text("path").or_else(fallback),
                )
            }
            "change_cwd" => {
                chip_is_path = true;
                (
                    &icons::FOLDER,
                    "Change directory".into(),
                    text("path").or_else(fallback),
                )
            }
            "activate_skill" => (&icons::SPARKLE, "Load skill".into(), text("name")),
            "edit_scratchpad" => {
                let n = edits(&args).len();
                (
                    &icons::NOTE_PENCIL,
                    "Update scratchpad".into(),
                    Some(if n == 1 {
                        "1 edit".into()
                    } else {
                        format!("{n} edits")
                    }),
                )
            }
            "read_scratchpad" => (&icons::NOTE, "Read scratchpad".into(), None),
            "subagent" => {
                let title = match action {
                    "start" | "run" | "spawn" => "Start agent",
                    "message" | "send" | "post" => "Message agent",
                    "wait" => "Wait for agent",
                    "cancel" => "Cancel agent",
                    "dismiss" => "Dismiss agent",
                    "inspect" => "Inspect agent",
                    _ => "Inspect agents",
                };
                (&icons::ROBOT, title.into(), text("agent"))
            }
            "peer_session" => {
                let title = match action {
                    "discover" => "Discover sessions",
                    "send" => "Message session",
                    "inspect" => "Inspect peer query",
                    "wait" => "Wait for peer query",
                    _ => "Peer session",
                };
                let chip = if action == "discover" {
                    Some(
                        if args.get("children").and_then(Value::as_bool) == Some(true) {
                            "child sessions"
                        } else {
                            "available sessions"
                        }
                        .to_owned(),
                    )
                } else {
                    text("message")
                        .map(|m| one_line(&m, 400))
                        .or_else(|| text("sessionId"))
                };
                (&icons::ARROWS_LEFT_RIGHT, title.into(), chip)
            }
            "create_session" => (
                &icons::PLUS_SQUARE,
                "Create session".into(),
                text("name").or_else(|| text("cwd")),
            ),
            "delete_session" => (&icons::TRASH, "Delete sessions".into(), None),
            "show_image" => {
                chip_is_path = true;
                file = text("path");
                (
                    &icons::IMAGE,
                    "Show image".into(),
                    text("path").or_else(|| text("caption")),
                )
            }
            "inspect_image" => {
                chip_is_path = true;
                file = text("path");
                (&icons::IMAGE, "Inspect image".into(), text("path"))
            }
            "open_url" => (&icons::WRENCH, "Open URL".into(), text("url")),
            "confirm_from_user" => (
                &icons::CHAT_CIRCLE_DOTS,
                "Confirm".into(),
                text("title").map(|t| one_line(&t, 400)),
            ),
            "input_from_user" | "select_from_user" => (
                &icons::CHAT_CIRCLE_DOTS,
                "Ask".into(),
                text("title").map(|t| one_line(&t, 400)),
            ),
            "guided_questions" => (
                &icons::CHAT_CIRCLE_DOTS,
                "Ask questions".into(),
                text("title").map(|t| one_line(&t, 400)),
            ),
            _ => match plugin {
                Some((plugin, tool)) => (&icons::PLUG, humanize(tool), Some(plugin.to_owned())),
                None => (&icons::WRENCH, humanize(name), fallback()),
            },
        }
    };
    let mut facts = Vec::new();
    if kind == "edit" || kind == "edit_scratchpad" {
        let (added, removed) = edits(&args).iter().fold((0, 0), |(a, r), (old, new)| {
            let (da, dr) = changed_lines(old, new);
            (a + da, r + dr)
        });
        if added + removed > 0 {
            facts.push(Fact {
                text: format!("+{added}"),
                tone: Tone::Success,
            });
            facts.push(Fact {
                text: format!("\u{2212}{removed}"),
                tone: Tone::Danger,
            });
        }
    }
    ToolCall {
        id,
        icon,
        title,
        chip,
        chip_is_path,
        facts,
        status: Status::Running,
        file,
        start_line,
        output: String::new(),
    }
}

/// Folds a call's recorded result into it.
fn finish(call: &mut ToolCall, result: &TranscriptMessage) {
    let failed = result.is_error == Some(true);
    call.status = if failed { Status::Failed } else { Status::Done };
    let mut output = result.text();
    if output.len() > OUTPUT_LIMIT {
        let mut end = OUTPUT_LIMIT;
        while !output.is_char_boundary(end) {
            end -= 1;
        }
        output.truncate(end);
        output.push_str("\n…");
    }
    let details = result.details.as_ref().and_then(Value::as_object);
    let integer = |key: &str| details.and_then(|d| d.get(key)).and_then(Value::as_i64);
    let name = result.tool_name.as_deref().unwrap_or("").to_lowercase();
    if matches!(name.as_str(), "bash" | "shell" | "exec" | "exec_command") {
        if details
            .and_then(|d| d.get("timedOut"))
            .and_then(Value::as_bool)
            == Some(true)
        {
            call.facts = vec![Fact {
                text: "timed out".into(),
                tone: Tone::Danger,
            }];
            call.status = Status::Failed;
        } else if let Some(code) = integer("exitCode").filter(|c| *c != 0) {
            call.facts = vec![Fact {
                text: format!("exit {code}"),
                tone: Tone::Danger,
            }];
            call.status = Status::Failed;
        }
    } else if failed {
        call.facts.clear();
    } else {
        match name.as_str() {
            "read" => {
                // The chip names the lines the read returned.
                if let Some(chip) = call.chip.as_mut() {
                    let count = result.text().lines().count();
                    if count == 0 {
                        chip.push_str(" · empty");
                    } else {
                        chip.push_str(&format!(
                            ":{}\u{2013}{}",
                            call.start_line,
                            call.start_line + count - 1
                        ));
                    }
                }
            }
            "grep" => {
                if let Some(count) = integer("matchCount") {
                    call.facts = vec![Fact {
                        text: if count == 1 {
                            "1 match".into()
                        } else {
                            format!("{count} matches")
                        },
                        tone: Tone::Muted,
                    }];
                }
            }
            "find" | "glob" => {
                if let Some(count) = integer("count") {
                    call.facts = vec![Fact {
                        text: if count == 1 {
                            "1 file".into()
                        } else {
                            format!("{count} files")
                        },
                        tone: Tone::Muted,
                    }];
                }
            }
            "ls" => {
                if let Some(count) = integer("count") {
                    call.facts = vec![Fact {
                        text: if count == 1 {
                            "1 entry".into()
                        } else {
                            format!("{count} entries")
                        },
                        tone: Tone::Muted,
                    }];
                }
            }
            _ => {}
        }
    }
    call.output = output;
}

fn edits(args: &serde_json::Map<String, Value>) -> Vec<(String, String)> {
    let pair = |value: &Value| -> Option<(String, String)> {
        Some((
            value.get("oldText")?.as_str()?.to_owned(),
            value.get("newText")?.as_str()?.to_owned(),
        ))
    };
    match args.get("edits").and_then(Value::as_array) {
        Some(list) => list.iter().filter_map(pair).collect(),
        None => pair(&Value::Object(args.clone())).into_iter().collect(),
    }
}

/// The lines an edit adds and removes: those outside the longest run of
/// lines the old and new text share in order.
fn changed_lines(old: &str, new: &str) -> (usize, usize) {
    let (a, b): (Vec<&str>, Vec<&str>) = (old.lines().collect(), new.lines().collect());
    if a.len() * b.len() > 400_000 {
        return (b.len(), a.len());
    }
    let mut previous = vec![0usize; b.len() + 1];
    for line in &a {
        let mut current = vec![0usize; b.len() + 1];
        for (j, other) in b.iter().enumerate() {
            current[j + 1] = if line == other {
                previous[j] + 1
            } else {
                previous[j + 1].max(current[j])
            };
        }
        previous = current;
    }
    let common = previous[b.len()];
    (b.len() - common, a.len() - common)
}

/// The tool name Kit gives an MCP server's tool, as `ToolPresentation.mcpToolName`.
pub fn mcp_tool_name(server: &str) -> String {
    let mut name = String::new();
    let mut underscore = false;
    for c in server.to_lowercase().chars() {
        if c.is_ascii() && (c.is_ascii_alphanumeric() || c == '_' || c == '-') {
            name.push(c);
            underscore = false;
        } else if !underscore {
            name.push('_');
            underscore = true;
        }
    }
    name.trim_matches(|c| c == '_' || c == '-').to_owned()
}

fn line_label(count: usize) -> String {
    if count == 1 {
        "1 line".into()
    } else {
        format!("{count} lines")
    }
}

fn humanize(name: &str) -> String {
    let spaced = name.replace(['_', '-'], " ");
    let mut chars = spaced.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
        None => String::new(),
    }
}

fn one_line(text: &str, limit: usize) -> String {
    let joined = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if joined.chars().count() <= limit {
        return joined;
    }
    let mut cut: String = joined.chars().take(limit).collect();
    cut.push('…');
    cut
}

#[cfg(test)]
mod tests {
    use super::*;

    fn messages(value: serde_json::Value) -> Vec<TranscriptMessage> {
        serde_json::from_value(value).unwrap()
    }

    #[test]
    fn consecutive_calls_are_one_batch_and_results_fold_into_them() {
        let messages = messages(serde_json::json!([
            {"id": "m1", "role": "user", "content": [{"kind": "text", "text": "Fix it"}]},
            {"id": "m2", "role": "assistant", "content": [
                {"kind": "toolCall", "toolCallId": "t1", "toolName": "read", "arguments": "{\"path\":\"src/a.rs\"}"}]},
            {"id": "m3", "role": "tool", "toolCallId": "t1", "toolName": "read", "content": [{"kind": "text", "text": "fn a() {}\n"}]},
            {"id": "m4", "role": "assistant", "content": [
                {"kind": "toolCall", "toolCallId": "t2", "toolName": "bash", "arguments": "{\"command\":\"cargo  test\\n\"}"}]},
            {"id": "m5", "role": "tool", "toolCallId": "t2", "toolName": "bash", "details": {"exitCode": 1},
             "content": [{"kind": "text", "text": "failed"}]},
            {"id": "m6", "role": "assistant", "content": [{"kind": "text", "text": "Done."}]}
        ]));
        let rows = rows(&messages, &[], false);
        assert_eq!(rows.len(), 3);
        assert!(matches!(&rows[0], Row::User { text, .. } if text == "Fix it"));
        let Row::Tools { items, .. } = &rows[1] else {
            panic!("the second row is the batch")
        };
        assert_eq!(call_count(items), 2);
        assert_eq!(failure_count(items), 1);
        let ToolItem::Call(read) = &items[0] else {
            panic!()
        };
        assert_eq!(
            (read.title.as_str(), read.chip.as_deref(), read.status),
            ("Read file", Some("src/a.rs:1\u{2013}1"), Status::Done)
        );
        assert_eq!(read.file.as_deref(), Some("src/a.rs"));
        let ToolItem::Call(bash) = &items[1] else {
            panic!()
        };
        assert_eq!(
            (bash.title.as_str(), bash.chip.as_deref()),
            ("Run command", Some("cargo test"))
        );
        assert_eq!(
            bash.facts,
            vec![Fact {
                text: "exit 1".into(),
                tone: Tone::Danger
            }]
        );
        assert!(matches!(&rows[2], Row::Prose { text, .. } if text == "Done."));
    }

    #[test]
    fn an_edit_counts_its_sections_and_changed_lines() {
        let arguments = serde_json::json!({"path": "a.rs", "edits": [
            {"oldText": "one\ntwo\nthree", "newText": "one\n2\nthree\nfour"},
            {"oldText": "x", "newText": "x"}
        ]})
        .to_string();
        let call = present("t".into(), "edit", &arguments, &[]);
        assert_eq!(call.title, "Edit 2 sections");
        assert_eq!(
            call.facts,
            vec![
                Fact {
                    text: "+2".into(),
                    tone: Tone::Success
                },
                Fact {
                    text: "\u{2212}1".into(),
                    tone: Tone::Danger
                }
            ]
        );
    }

    #[test]
    fn a_call_without_a_result_is_running_only_while_a_turn_is() {
        let messages = messages(serde_json::json!([
            {"id": "m1", "role": "assistant", "content": [
                {"kind": "toolCall", "toolCallId": "t1", "toolName": "ls", "arguments": "{\"path\":\".\"}"}]}
        ]));
        let status = |active| match &rows(&messages, &[], active)[0] {
            Row::Tools { items, .. } => match &items[0] {
                ToolItem::Call(call) => call.status,
                _ => panic!(),
            },
            _ => panic!(),
        };
        assert_eq!(status(true), Status::Running);
        assert_eq!(status(false), Status::NotRun);
    }

    #[test]
    fn an_mcp_call_is_titled_by_its_server_and_action() {
        let call = present(
            "t".into(),
            "paper",
            "{\"action\":\"call\",\"tool\":\"get_jsx\"}",
            &["paper".into()],
        );
        assert_eq!(
            (call.title.as_str(), call.chip.as_deref()),
            ("Call paper", Some("get_jsx"))
        );
        let plain = present("t".into(), "show_thing", "{}", &[]);
        assert_eq!((plain.title.as_str(), plain.chip), ("Show thing", None));
    }
}
