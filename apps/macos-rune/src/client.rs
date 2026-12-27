//! A blocking client for the Kit session API.
//!
//! It discovers the local Kit Server from `~/.kit/run/server.json` and
//! `server.token` (or `$KIT_HOME`), and sends the three headers every session
//! request needs: bearer authorization, the instance id, and the protocol
//! version.

use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use crate::models::{
    ActivityEntry, ActivityList, CreateSessionInput, InteractionResponse, Model, ModelList,
    PromptInput, SessionFileIndex, SessionInfo, SessionList, SessionSnapshot, Settings,
    WorkspaceRef,
};

#[derive(Clone)]
pub struct KitClient {
    base: String,
    token: String,
    instance: String,
    protocol: String,
    http: reqwest::blocking::Client,
    stream_http: reqwest::blocking::Client,
    pub server_version: String,
}

impl KitClient {
    /// Connects to the Kit Server registered for this home.
    pub fn local() -> Result<Self, String> {
        let home = kit_home();
        let run = home.join("run");
        let registry: serde_json::Value = read_json(&run.join("server.json"))?;
        let base = registry
            .get("url")
            .and_then(|v| v.as_str())
            .ok_or("server.json has no url")?
            .trim_end_matches('/')
            .to_owned();
        let instance = registry
            .get("instanceId")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .to_owned();
        let protocol = registry
            .get("protocolVersion")
            .and_then(|v| v.as_u64())
            .map(|v| v.to_string())
            .ok_or("server.json has no protocolVersion")?;
        let server_version = registry
            .get("kitVersion")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .to_owned();
        let token = std::fs::read_to_string(run.join("server.token"))
            .map_err(|e| format!("read server.token: {e}"))?
            .trim()
            .to_owned();
        if token.is_empty() {
            return Err("server.token is empty".into());
        }
        let http = reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(30))
            .build()
            .map_err(|e| e.to_string())?;
        let stream_http = reqwest::blocking::Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .build()
            .map_err(|e| e.to_string())?;
        Ok(Self {
            base,
            token,
            instance,
            protocol,
            http,
            stream_http,
            server_version,
        })
    }

    pub fn server_label(&self) -> String {
        let host = self
            .base
            .trim_start_matches("http://")
            .trim_start_matches("https://");
        if self.server_version.is_empty() {
            host.to_owned()
        } else {
            format!("{host} · {}", self.server_version)
        }
    }

    fn get(&self, path: &str) -> reqwest::blocking::RequestBuilder {
        self.http
            .get(format!("{}{}", self.base, path))
            .header("Authorization", format!("Bearer {}", self.token))
            .header("X-Kit-Instance-ID", &self.instance)
            .header("X-Kit-Protocol-Version", &self.protocol)
    }

    fn post(&self, path: &str) -> reqwest::blocking::RequestBuilder {
        self.http
            .post(format!("{}{}", self.base, path))
            .header("Authorization", format!("Bearer {}", self.token))
            .header("X-Kit-Instance-ID", &self.instance)
            .header("X-Kit-Protocol-Version", &self.protocol)
    }

    pub fn health(&self) -> Result<serde_json::Value, String> {
        let resp = self.get("/v1/health").send().map_err(|e| e.to_string())?;
        decode(resp)
    }

    pub fn list_sessions(&self) -> Result<Vec<SessionInfo>, String> {
        let resp = self.get("/v1/sessions").send().map_err(|e| e.to_string())?;
        let list: SessionList = decode(resp)?;
        Ok(list.sessions)
    }

    pub fn create_session(&self, input: &CreateSessionInput) -> Result<SessionInfo, String> {
        let resp = self
            .post("/v1/sessions")
            .json(input)
            .send()
            .map_err(|e| e.to_string())?;
        decode(resp)
    }

    /// The sessions doing something now, and what.
    pub fn activity(&self) -> Result<Vec<ActivityEntry>, String> {
        let resp = self
            .get("/v1/sessions/activity")
            .send()
            .map_err(|e| e.to_string())?;
        let list: ActivityList = decode(resp)?;
        Ok(list.sessions)
    }

    pub fn models(&self) -> Result<Vec<Model>, String> {
        let resp = self.get("/v1/models").send().map_err(|e| e.to_string())?;
        let list: ModelList = decode(resp)?;
        Ok(list.models)
    }

    pub fn settings(&self) -> Result<Settings, String> {
        let resp = self.get("/v1/settings").send().map_err(|e| e.to_string())?;
        decode(resp)
    }

    pub fn snapshot(&self, session: &str) -> Result<SessionSnapshot, String> {
        let resp = self
            .get(&format!("/v1/sessions/{session}"))
            .send()
            .map_err(|e| e.to_string())?;
        decode(resp)
    }

    /// Submits a prompt: the server starts a turn, or queues it behind the
    /// one that is running. It answers once the prompt is admitted, not when
    /// the turn ends.
    pub fn prompt(&self, session: &str, text: &str) -> Result<(), String> {
        let resp = self
            .post(&format!("/v1/sessions/{session}/turns/submissions"))
            .json(&PromptInput { text })
            .send()
            .map_err(|e| e.to_string())?;
        if resp.status().is_success() {
            Ok(())
        } else {
            Err(error_text(resp))
        }
    }

    /// Asks the server to stop a turn.
    pub fn abort(&self, session: &str, turn: &str) -> Result<(), String> {
        let resp = self
            .post(&format!("/v1/sessions/{session}/turns/{turn}/abort"))
            .send()
            .map_err(|e| e.to_string())?;
        if resp.status().is_success() {
            Ok(())
        } else {
            Err(error_text(resp))
        }
    }

    pub fn file_index(&self, session: &str) -> Result<SessionFileIndex, String> {
        let resp = self
            .get(&format!("/v1/sessions/{session}/files"))
            .send()
            .map_err(|e| e.to_string())?;
        decode(resp)
    }

    /// Reads a file by its path in the session's workspace, as the file index
    /// lists it. The download takes the workspace's ID with a workspace path;
    /// without one it reads an absolute host path.
    pub fn read_file(&self, session: &str, path: &str) -> Result<String, String> {
        let resp = self
            .get(&format!("/v1/sessions/{session}/workspace"))
            .send()
            .map_err(|e| e.to_string())?;
        let workspace: WorkspaceRef = decode(resp)?;
        let resp = self
            .get(&format!("/v1/sessions/{session}/files/content"))
            .query(&[
                ("workspaceId", workspace.workspace_id.as_str()),
                ("path", path),
            ])
            .send()
            .map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            return Err(error_text(resp));
        }
        resp.text().map_err(|e| e.to_string())
    }

    pub fn respond(
        &self,
        session: &str,
        interaction: &str,
        response: &InteractionResponse,
    ) -> Result<(), String> {
        let resp = self
            .post(&format!(
                "/v1/sessions/{session}/interactions/{interaction}/response"
            ))
            .json(response)
            .send()
            .map_err(|e| e.to_string())?;
        if resp.status().is_success() {
            Ok(())
        } else {
            Err(error_text(resp))
        }
    }

    /// Reads a session's event stream from just after `cursor` until `stop` is
    /// set, the server asks for a resync, the stream ends, or `on_events`,
    /// which gets each page of events, fails.
    pub fn read_events(
        &self,
        session: &str,
        cursor: &EventCursor,
        stop: &AtomicBool,
        mut on_events: impl FnMut(EventPage) -> Result<(), String>,
    ) -> StreamEnd {
        let mut url = format!("{}/v1/sessions/{}/events/stream", self.base, session);
        // A stream id is `stream_` and hex digits, so it needs no escaping.
        if !cursor.stream.is_empty() {
            url.push_str(&format!("?stream={}&after={}", cursor.stream, cursor.after));
        }
        let request = self
            .stream_http
            .get(url)
            .header("Authorization", format!("Bearer {}", self.token))
            .header("X-Kit-Instance-ID", &self.instance)
            .header("X-Kit-Protocol-Version", &self.protocol)
            .header("Accept", "text/event-stream");
        let resp = match request.send() {
            Ok(resp) if resp.status().is_success() => resp,
            Ok(resp) => return StreamEnd::Dropped(error_text(resp)),
            Err(error) => return StreamEnd::Dropped(error.to_string()),
        };
        let mut reader = BufReader::new(resp);
        let mut frame = SseFrame::default();
        let mut line = String::new();
        loop {
            if stop.load(Ordering::Relaxed) {
                return StreamEnd::Stopped;
            }
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) => return StreamEnd::Dropped("event stream closed".into()),
                Ok(_) => {}
                Err(error) => return StreamEnd::Dropped(error.to_string()),
            }
            let Some((name, data)) = frame.line(&line) else {
                continue;
            };
            match decode_record(&name, &data) {
                Ok(StreamRecord::Events(page)) => {
                    if let Err(error) = on_events(page) {
                        return StreamEnd::Dropped(error);
                    }
                }
                Ok(StreamRecord::Resync) => return StreamEnd::Resync,
                Err(error) => return StreamEnd::Dropped(error),
            }
        }
    }
}

/// A place in a session's event stream: the stream and the last event read.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct EventCursor {
    pub stream: String,
    pub after: i64,
}

/// Why reading an event stream ended.
#[derive(Debug, PartialEq)]
pub enum StreamEnd {
    Stopped,
    /// The server can't continue from the cursor; read a snapshot and start from its cursor.
    Resync,
    Dropped(String),
}

/// One `session.events` record: the kinds of its events and the last one's sequence.
#[derive(Debug, PartialEq)]
pub struct EventPage {
    pub last_sequence: i64,
    pub kinds: Vec<String>,
}

#[derive(Debug, PartialEq)]
enum StreamRecord {
    Events(EventPage),
    Resync,
}

/// Collects the lines of one server-sent event until the blank line that ends it.
#[derive(Default)]
struct SseFrame {
    name: String,
    data: String,
}

impl SseFrame {
    /// Takes one line; returns the event's name and data when the line ends an event.
    fn line(&mut self, line: &str) -> Option<(String, String)> {
        let line = line.trim_end_matches(['\n', '\r']);
        if line.is_empty() {
            let (name, data) = (
                std::mem::take(&mut self.name),
                std::mem::take(&mut self.data),
            );
            // A heartbeat is a comment and a blank line, so it ends no event.
            return (!data.is_empty()).then_some((name, data));
        }
        let (field, value) = line.split_once(':').unwrap_or((line, ""));
        let value = value.strip_prefix(' ').unwrap_or(value);
        match field {
            "event" => self.name = value.to_owned(),
            "data" => {
                if !self.data.is_empty() {
                    self.data.push('\n');
                }
                self.data.push_str(value);
            }
            _ => {}
        }
        None
    }
}

fn decode_record(name: &str, data: &str) -> Result<StreamRecord, String> {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Batch {
        #[serde(default)]
        last_sequence: i64,
        #[serde(default)]
        resync_required: bool,
        #[serde(default)]
        events: Vec<Event>,
    }
    #[derive(serde::Deserialize)]
    struct Event {
        #[serde(default)]
        sequence: i64,
        #[serde(default)]
        kind: String,
    }
    let batch: Batch =
        serde_json::from_str(data).map_err(|e| format!("event stream record: {e}"))?;
    match name {
        "session.resync" => Ok(StreamRecord::Resync),
        "session.events" if batch.resync_required => Ok(StreamRecord::Resync),
        "session.events" => Ok(StreamRecord::Events(EventPage {
            last_sequence: batch
                .events
                .iter()
                .map(|e| e.sequence)
                .fold(batch.last_sequence, i64::max),
            kinds: batch.events.into_iter().map(|e| e.kind).collect(),
        })),
        other => Err(format!("event stream sent an unknown record {other:?}")),
    }
}

fn kit_home() -> PathBuf {
    if let Some(home) = std::env::var_os("KIT_HOME") {
        return PathBuf::from(home);
    }
    let user = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_default();
    user.join(".kit")
}

fn read_json(path: &Path) -> Result<serde_json::Value, String> {
    let text =
        std::fs::read_to_string(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    serde_json::from_str(&text).map_err(|e| format!("parse {}: {e}", path.display()))
}

fn decode<T: serde::de::DeserializeOwned>(resp: reqwest::blocking::Response) -> Result<T, String> {
    if !resp.status().is_success() {
        return Err(error_text(resp));
    }
    resp.json().map_err(|e| e.to_string())
}

fn error_text(resp: reqwest::blocking::Response) -> String {
    let status = resp.status();
    let body = resp.text().unwrap_or_default();
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&body) {
        if let Some(err) = v.get("error") {
            let code = err.get("code").and_then(|c| c.as_str()).unwrap_or("");
            let message = err.get("message").and_then(|m| m.as_str()).unwrap_or("");
            if !code.is_empty() || !message.is_empty() {
                return format!("{status}: {code} {message}").trim().to_owned();
            }
        }
    }
    format!("{status}: {body}")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The records a stream body holds, read as `read_events` reads them.
    fn records(body: &str) -> Vec<Result<StreamRecord, String>> {
        let mut frame = SseFrame::default();
        body.split_inclusive('\n')
            .filter_map(|line| frame.line(line))
            .map(|(name, data)| decode_record(&name, &data))
            .collect()
    }

    #[test]
    fn a_stream_yields_each_page_of_events_and_skips_heartbeats() {
        let body = concat!(
            ": connected\n\n",
            "event: session.events\n",
            "id: stream_a:7\n",
            r#"data: {"streamId":"stream_a","firstSequence":6,"lastSequence":7,"events":["#,
            r#"{"streamId":"stream_a","sequence":6,"sessionId":"session_a","kind":"assistant.text.delta","text":"Hi"},"#,
            r#"{"streamId":"stream_a","sequence":7,"sessionId":"session_a","kind":"interaction.requested"}]}"#,
            "\n\n",
            ": heartbeat\n\n",
            "event: session.events\n",
            "id: stream_a:7\n",
            "data: {\"streamId\":\"stream_a\",\"events\":[]}\n\n",
        );
        assert_eq!(
            records(body),
            vec![
                Ok(StreamRecord::Events(EventPage {
                    last_sequence: 7,
                    kinds: vec![
                        "assistant.text.delta".into(),
                        "interaction.requested".into()
                    ],
                })),
                Ok(StreamRecord::Events(EventPage {
                    last_sequence: 0,
                    kinds: Vec::new()
                })),
            ]
        );
    }

    /// Serves `body` as one event stream, and returns a client for it and the request line it got.
    fn serve(body: &'static str) -> (KitClient, std::thread::JoinHandle<String>) {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            let mut chunk = [0u8; 1024];
            while !request.windows(4).any(|w| w == b"\r\n\r\n") {
                let read = socket.read(&mut chunk).unwrap();
                request.extend_from_slice(&chunk[..read]);
            }
            let head =
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
            socket.write_all(head.as_bytes()).unwrap();
            socket.write_all(body.as_bytes()).unwrap();
            String::from_utf8_lossy(&request)
                .lines()
                .next()
                .unwrap_or_default()
                .to_owned()
        });
        let http = reqwest::blocking::Client::new();
        let client = KitClient {
            base,
            token: "t".into(),
            instance: "i".into(),
            protocol: "1".into(),
            http: http.clone(),
            stream_http: http,
            server_version: String::new(),
        };
        (client, server)
    }

    #[test]
    fn reading_starts_after_the_cursor_and_ends_at_a_resync_or_when_the_stream_closes() {
        let stop = AtomicBool::new(false);
        let cursor = EventCursor {
            stream: "stream_a".into(),
            after: 7,
        };
        let (client, server) = serve(concat!(
            ": connected\n\n",
            "event: session.events\nid: stream_a:8\n",
            "data: {\"streamId\":\"stream_a\",\"events\":[{\"sequence\":8,\"kind\":\"turn.completed\"}]}\n\n",
            "event: session.resync\ndata: {\"resyncRequired\":true,\"events\":[]}\n\n",
        ));
        let mut pages = Vec::new();
        let end = client.read_events("session_a", &cursor, &stop, |page| {
            pages.push(page);
            Ok(())
        });
        assert_eq!(end, StreamEnd::Resync);
        assert_eq!(
            pages,
            vec![EventPage {
                last_sequence: 8,
                kinds: vec!["turn.completed".into()]
            }]
        );
        assert_eq!(
            server.join().unwrap(),
            "GET /v1/sessions/session_a/events/stream?stream=stream_a&after=7 HTTP/1.1"
        );

        let (client, server) = serve(": connected\n\n");
        let end = client.read_events("session_a", &EventCursor::default(), &stop, |_| Ok(()));
        assert_eq!(end, StreamEnd::Dropped("event stream closed".into()));
        assert_eq!(
            server.join().unwrap(),
            "GET /v1/sessions/session_a/events/stream HTTP/1.1"
        );
    }

    #[test]
    fn a_resync_record_ends_the_stream_and_an_unknown_one_is_an_error() {
        let resync = "event: session.resync\ndata: {\"resyncRequired\":true,\"events\":[]}\n\n";
        assert_eq!(records(resync), vec![Ok(StreamRecord::Resync)]);
        let unknown = "event: session.other\ndata: {\"events\":[]}\n\n";
        assert_eq!(
            records(unknown),
            vec![Err(
                "event stream sent an unknown record \"session.other\"".into()
            )]
        );
    }
}
