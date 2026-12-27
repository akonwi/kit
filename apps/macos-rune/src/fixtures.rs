//! Scenes for headless snapshots (`--scene NAME`): the states the Kit App
//! Paper file draws, built without a server so a snapshot can be set beside
//! its artboard.

use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

use crate::models::{ActivityEntry, Model, SessionInfo, SessionSnapshot};
use crate::state::App;
use crate::worker::Update;

pub const SCENES: &[(&str, fn(&mut App))] = &[
    ("session", session),
    ("launcher", launcher),
    ("new-session", new_session),
    ("confirm", confirm),
    ("confirm-plugin", confirm_plugin),
    ("select", select),
    ("select-long", select_long),
    ("several", several),
    ("sending", sending),
    ("input", input),
    ("unsupported", unsupported),
];

fn home() -> String {
    std::env::var("HOME").unwrap_or_default()
}

/// A session last updated `minutes` ago, so the launcher's ages read as the artboard's.
fn info(id: &str, name: &str, project: &str, parent: Option<&str>, minutes: i64) -> Value {
    json!({
        "id": id, "name": name, "cwd": format!("{}/Developer/agent/{project}", home()),
        "model": "anthropic/claude-opus-4-6", "thinkingLevel": "high",
        "parentSessionId": parent, "updatedAt": ago(minutes)
    })
}

/// The RFC 3339 time `minutes` before now.
fn ago(minutes: i64) -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let then = now - minutes * 60;
    let (days, clock) = (then.div_euclid(86_400), then.rem_euclid(86_400));
    // Civil from days, after Howard Hinnant.
    let z = days + 719_468;
    let (era, doe) = (z.div_euclid(146_097), z.rem_euclid(146_097));
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (day, month) = (
        doy - (153 * mp + 2) / 5 + 1,
        if mp < 10 { mp + 3 } else { mp - 9 },
    );
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        clock / 3600,
        clock % 3600 / 60,
        clock % 60
    )
}

fn lines(prefix: &str, count: usize) -> String {
    (0..count)
        .map(|i| format!("{prefix} {i}"))
        .collect::<Vec<_>>()
        .join("\n")
}

fn edit(id: &str, path: &str, added: [usize; 2], removed: [usize; 2]) -> Value {
    let edits: Vec<Value> = (0..2)
        .map(|i| json!({"oldText": lines(&format!("old{i}"), removed[i]), "newText": lines(&format!("new{i}"), added[i])}))
        .collect();
    json!({"kind": "toolCall", "toolCallId": id, "toolName": "edit",
           "arguments": json!({"path": path, "edits": edits}).to_string()})
}

fn edit3(id: &str, path: &str) -> Value {
    let edits: Vec<Value> =
        (0..3).map(|i| json!({"oldText": lines(&format!("old{i}"), 4), "newText": lines(&format!("new{i}"), if i < 2 { 13 } else { 12 })})).collect();
    json!({"kind": "toolCall", "toolCallId": id, "toolName": "edit",
           "arguments": json!({"path": path, "edits": edits}).to_string()})
}

fn result(id: &str, tool: &str, text: &str) -> Value {
    json!({"id": format!("result-{id}"), "role": "tool", "toolCallId": id, "toolName": tool,
           "content": [{"kind": "text", "text": text}]})
}

/// The conversation of "5 · Active session · side tabs".
fn tiling_messages() -> Value {
    json!([
        {"id": "m1", "role": "user", "content": [{"kind": "text", "text":
            "Split the review into its own tile and keep the agent on the left. The reviewer should be able to run beside it."}]},
        {"id": "m2", "role": "assistant", "content": [
            {"kind": "toolCall", "toolCallId": "t1", "toolName": "read",
             "arguments": json!({"path": "Models/WorkspaceSplitTree.swift", "offset": 30, "limit": 31}).to_string()}]},
        result("t1", "read", &lines("line", 31)),
        {"id": "m3", "role": "assistant", "content": [edit("t2", "Models/WorkspaceSplitTree.swift", [11, 11], [2, 2])]},
        result("t2", "edit", "Edited"),
        {"id": "m4", "role": "assistant", "content": [edit3("t3", "Views/WorkspaceLayout.swift")]},
        result("t3", "edit", "Edited"),
        {"id": "m5", "role": "assistant", "content": [edit("t4", "Views/TerminalSurfaceView.swift", [13, 13], [8, 7])]},
        result("t4", "edit", "Edited"),
        {"id": "m6", "role": "assistant", "content": [{"kind": "text", "text":
            "The workspace is now a split tree of tiles, and every tile holds tabs. New panes open as a tab in the focused tile; split or drag one to an edge to put it beside the conversation.\n\nI started a reviewer on the change. It will report back here when it's done."}]}
    ])
}

fn snapshot(session: Value, messages: Value, pending: Value, active: bool) -> SessionSnapshot {
    serde_json::from_value(json!({
        "session": session, "messages": messages, "pendingInteractions": pending,
        "activeTurnId": if active { Some("turn") } else { None }
    }))
    .expect("a fixture snapshot")
}

fn offline(app: &mut App) {
    app.offline = true;
    app.connected = true;
    app.models = vec![Model {
        id: "anthropic/claude-opus-4-6".into(),
        name: "Opus 4.6".into(),
        provider: "anthropic".into(),
        thinking_levels: ["off", "low", "medium", "high"].map(str::to_owned).to_vec(),
        available: true,
    }];
}

fn catalog(app: &mut App) -> Vec<Value> {
    offline(app);
    let sessions = vec![
        info("tiling", "Tiling the native shell", "kit", None, 1),
        info("terminal", "Terminal pane spike", "kit", Some("tiling"), 12),
        info("ghostty", "Ghostty build flags", "kit", Some("tiling"), 130),
        info("parser", "Parser error recovery", "ard", None, 3),
        info("parser-a", "Recovery tests", "ard", Some("parser"), 60 * 30),
        info(
            "parser-b",
            "Error spans",
            "ard",
            Some("parser"),
            60 * 24 * 3,
        ),
        info("release", "Release 0.40 notes", "kit", None, 5),
        info("paper", "Paper MCP setup", "kit", None, 60 * 24 * 8),
    ];
    app.sessions = sessions
        .iter()
        .map(|s| serde_json::from_value::<SessionInfo>(s.clone()).expect("a fixture session"))
        .collect();
    sessions
}

/// Opens the artboard's tabs, each with its own (empty unless given) transcript.
fn workspace(app: &mut App) {
    let sessions = catalog(app);
    for session in &sessions {
        let id = session["id"].as_str().unwrap_or_default().to_owned();
        app.open_session(&id);
        let (messages, active) = if id == "tiling" {
            (tiling_messages(), true)
        } else {
            (json!([]), false)
        };
        app.apply(Update::Snapshot(snapshot(
            session.clone(),
            messages,
            json!([]),
            active,
        )));
    }
    app.apply(Update::Activity(
        [
            ("tiling", "running"),
            ("parser-a", "running"),
            ("parser-b", "running"),
            ("release", "awaitingResponse"),
        ]
        .map(|(id, status)| ActivityEntry {
            session_id: id.into(),
            status: status.into(),
        })
        .to_vec(),
    ));
    app.finished
        .extend(["terminal", "parser"].map(str::to_owned));
    app.collapsed.insert("parser".into());
}

fn session(app: &mut App) {
    workspace(app);
    app.open_session("tiling");
}

/// "4 · Empty · no open session": the launcher, with the open tabs still listed beside it.
fn launcher(app: &mut App) {
    offline(app);
    let open = [
        info("tiling", "Tiling the native shell", "kit", None, 1),
        info("review", "Review the split tree", "kit", Some("tiling"), 4),
        info("release", "Release 0.40 notes", "kit", None, 2),
        info("parser", "Parser error recovery", "ard", None, 3),
    ];
    let closed = [
        info("codegen", "Go target codegen", "ard", None, 12),
        info("paper", "Paper MCP setup", "kit", None, 130),
        info("flexoki", "Flexoki theme import", "kit", None, 60 * 30),
        info(
            "exhaustive",
            "Pattern match exhaustiveness",
            "ard",
            None,
            60 * 24 * 3,
        ),
        info("notes", "Scratch notes", "scratch", None, 60 * 24 * 8),
    ];
    app.sessions = open
        .iter()
        .chain(&closed)
        .map(|s| serde_json::from_value::<SessionInfo>(s.clone()).expect("a fixture session"))
        .collect();
    for session in &open {
        app.open_session(session["id"].as_str().unwrap_or_default());
        app.apply(Update::Snapshot(snapshot(
            session.clone(),
            json!([]),
            json!([]),
            false,
        )));
    }
    app.apply(Update::Activity(
        [
            ("tiling", "running"),
            ("release", "awaitingResponse"),
            ("parser", "running"),
        ]
        .map(|(id, status)| ActivityEntry {
            session_id: id.into(),
            status: status.into(),
        })
        .to_vec(),
    ));
    app.finished.insert("review".into());
    app.show_launcher();
}

fn new_session(app: &mut App) {
    launcher(app);
    app.begin_new_session();
}

fn asking(app: &mut App, interaction: Value) {
    asking_all(app, json!([interaction]));
}

fn asking_all(app: &mut App, interactions: Value) {
    workspace(app);
    let messages = json!([
        {"id": "m1", "role": "user", "content": [{"kind": "text", "text": "Cut 0.40 when you're happy with the tiles."}]},
        {"id": "m2", "role": "assistant", "content": [{"kind": "text", "text":
            "Tests pass and the changelog is drafted. Before I tag it I need a few choices from you."}]}
    ]);
    let session = info("release", "Release 0.40 notes", "kit", None, 5);
    app.open_session("release");
    app.apply(Update::Snapshot(snapshot(
        session,
        messages,
        interactions,
        false,
    )));
}

fn worktrees(id: &str, detail: &str) -> Value {
    json!({"id": id, "sessionId": "release", "kind": "confirm", "title": "Remove the three stale worktrees?", "detail": detail})
}

const WORKTREES: &str = "These have no unpushed commits and their branches are merged into main.";

fn several(app: &mut App) {
    asking_all(
        app,
        json!([
            worktrees("i1", WORKTREES),
            worktrees("i2", WORKTREES),
            worktrees("i3", WORKTREES)
        ]),
    );
}

fn sending(app: &mut App) {
    asking(app, worktrees("i1", WORKTREES));
    app.sending.insert("i1".into(), "release".into());
}

fn select_long(app: &mut App) {
    let models = [
        ("claude-sonnet-4-6", "Anthropic"),
        ("claude-opus-4-6", "Anthropic"),
        ("gpt-5.1", "OpenAI"),
        ("gpt-5.1-codex", "OpenAI"),
        ("gemini-3-pro", "Google"),
        ("gemini-3-flash", "Google"),
        ("grok-4", "xAI"),
        ("kimi-k2", "Moonshot"),
        ("qwen3-coder", "Alibaba"),
        ("deepseek-v3", "DeepSeek"),
        ("mistral-large", "Mistral"),
    ];
    let options: Vec<Value> = models
        .iter()
        .map(|(id, by)| json!({"id": id, "label": id, "detail": by}))
        .collect();
    asking(
        app,
        json!({"id": "i1", "sessionId": "release", "kind": "select", "title": "Which model should review the release?",
        "options": options}),
    );
    app.select_highlight.insert("i1".into(), 3);
}

fn confirm(app: &mut App) {
    asking(
        app,
        json!({"id": "i1", "sessionId": "release", "kind": "confirm", "title": "Remove the three stale worktrees?",
        "detail": "These have no unpushed commits and their branches are merged into main.\n\n```\n~/Developer/agent/kit-old-tui\n~/Developer/agent/kit-web-spike\n~/Developer/agent/kit-auth-retry\n```"}),
    );
}

fn confirm_plugin(app: &mut App) {
    asking(
        app,
        json!({"id": "i1", "sessionId": "release", "kind": "confirm", "title": "Force-push spike/macos-terminal-shell?",
        "detail": "The remote has 2 commits that aren't on your branch. Force-pushing drops them.",
        "plugin": {"pluginId": "git", "instance": "git"}, "confirmLabel": "Force push", "cancelLabel": "Keep remote", "defaultValue": false}),
    );
}

fn select(app: &mut App) {
    asking(
        app,
        json!({"id": "i1", "sessionId": "release", "kind": "select", "title": "Which version should this be?",
        "detail": "main has 41 commits since 0.39.0, including two protocol changes.",
        "options": [
            {"id": "patch", "label": "Patch", "detail": "0.39.1 · fixes only"},
            {"id": "minor", "label": "Minor", "detail": "0.40.0 · the tiling work and the new palette"},
            {"id": "major", "label": "Major", "detail": "1.0.0 · would also freeze the session API"}
        ]}),
    );
    app.select_highlight.insert("i1".into(), 1);
}

fn input(app: &mut App) {
    asking(
        app,
        json!({"id": "i1", "sessionId": "release", "kind": "input", "title": "What should the 0.40 release be called?",
        "detail": "Shown in the release title and the tag message.", "initialValue": "Tiles"}),
    );
}

fn unsupported(app: &mut App) {
    asking(
        app,
        json!({"id": "i1", "sessionId": "release", "kind": "canvas", "title": "Draw the new layout"}),
    );
}
