//! The Kit session API records this client reads.
//!
//! Mirrors the shapes published in `api/kit-session.openapi.json`. Every record
//! tolerates unknown members and missing optional ones, as the protocol asks
//! clients to.

use serde::Deserialize;

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionInfo {
    pub id: String,
    #[serde(default)]
    pub cwd: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub thinking_level: String,
    #[serde(default)]
    pub parent_session_id: Option<String>,
    #[serde(default)]
    pub parent_session_name: Option<String>,
    #[serde(default)]
    pub temporary: Option<bool>,
    #[serde(default)]
    pub created_at: String,
    #[serde(default)]
    pub updated_at: String,
    #[serde(default)]
    pub activity: Option<Activity>,
}

impl SessionInfo {
    pub fn title(&self) -> &str {
        self.name
            .as_deref()
            .filter(|n| !n.is_empty())
            .unwrap_or(&self.id)
    }

    pub fn project(&self) -> &str {
        self.cwd.rsplit('/').find(|s| !s.is_empty()).unwrap_or("")
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Activity {
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub since: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct SessionList {
    #[serde(default)]
    pub sessions: Vec<SessionInfo>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSnapshot {
    #[serde(default)]
    pub session: Option<SessionInfo>,
    #[serde(default)]
    pub messages: Vec<TranscriptMessage>,
    #[serde(default)]
    pub pending_interactions: Vec<InteractionRequest>,
    #[serde(default)]
    pub active_turn_id: Option<String>,
    #[serde(default)]
    pub has_more_messages: Option<bool>,
    #[serde(default)]
    pub previous_message_cursor: Option<String>,
    #[serde(default)]
    pub mcp_servers: Vec<McpServer>,
    /// The event stream this snapshot was read from, and the last event it includes.
    #[serde(default)]
    pub event_stream_id: String,
    #[serde(default)]
    pub event_cursor: i64,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct McpServer {
    #[serde(default)]
    pub name: String,
}

/// One entry of `GET /v1/sessions/activity`.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActivityEntry {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub status: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct ActivityList {
    #[serde(default)]
    pub sessions: Vec<ActivityEntry>,
}

/// One entry of `GET /v1/models`.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Model {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub thinking_levels: Vec<String>,
    #[serde(default)]
    pub available: bool,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct ModelList {
    #[serde(default)]
    pub models: Vec<Model>,
}

/// The part of `GET /v1/settings` a new session starts from.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    #[serde(default)]
    pub new_session_model: Option<String>,
    #[serde(default)]
    pub new_session_thinking_level: Option<String>,
    #[serde(default)]
    pub default_model: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptMessage {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub turn_id: String,
    #[serde(default)]
    pub sequence: i64,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub content: Vec<serde_json::Value>,
    #[serde(default)]
    pub created_at: String,
    #[serde(default)]
    pub is_error: Option<bool>,
    #[serde(default)]
    pub error_message: Option<String>,
    /// On a tool result: the call it answers.
    #[serde(default)]
    pub tool_call_id: Option<String>,
    #[serde(default)]
    pub tool_name: Option<String>,
    /// On a tool result: what the tool recorded about the run, such as an exit code.
    #[serde(default)]
    pub details: Option<serde_json::Value>,
}

impl TranscriptMessage {
    pub fn is_user(&self) -> bool {
        self.role == "user"
    }

    /// The plain text of this message's text blocks, in order.
    pub fn text(&self) -> String {
        let mut out = String::new();
        for block in &self.content {
            match block.get("kind").and_then(|k| k.as_str()) {
                Some("text") => {
                    if let Some(t) = block.get("text").and_then(|t| t.as_str()) {
                        if !out.is_empty() {
                            out.push_str("\n\n");
                        }
                        out.push_str(t);
                    }
                }
                _ => {}
            }
        }
        out
    }
}

/// The plugin a request came from.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginOwner {
    #[serde(default)]
    pub plugin_id: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InteractionRequest {
    #[serde(default)]
    pub plugin: Option<PluginOwner>,
    pub id: String,
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub placeholder: Option<String>,
    #[serde(default)]
    pub initial_value: Option<String>,
    #[serde(default)]
    pub default_value: Option<bool>,
    #[serde(default)]
    pub confirm_label: Option<String>,
    #[serde(default)]
    pub cancel_label: Option<String>,
    #[serde(default)]
    pub options: Vec<InteractionOption>,
    #[serde(default)]
    pub questions: Vec<serde_json::Value>,
    #[serde(default)]
    pub created_at: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct InteractionOption {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub detail: Option<String>,
}

/// `GET /v1/sessions/{id}/workspace`: the workspace a session's files are read in.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceRef {
    pub workspace_id: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionFileIndex {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub cwd: String,
    #[serde(default)]
    pub entries: Vec<FileIndexEntry>,
    #[serde(default)]
    pub truncated: bool,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileIndexEntry {
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub is_dir: bool,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptOutcome {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub turn_id: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub stop_reason: String,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub error_kind: Option<String>,
    #[serde(default)]
    pub error_message: Option<String>,
}

/// The body of `POST /v1/sessions/{id}/turns/prompt`.
#[derive(serde::Serialize)]
pub struct PromptInput<'a> {
    pub text: &'a str,
}

/// The body of `POST /v1/sessions/{id}/interactions/{interactionID}/response`.
#[derive(Default, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InteractionResponse {
    pub request_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub confirmed: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_option_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cancelled: Option<bool>,
}

/// The body of `POST /v1/sessions`.
#[derive(Clone, Debug, Default, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateSessionInput {
    pub cwd: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thinking_level: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub temporary: Option<bool>,
}
