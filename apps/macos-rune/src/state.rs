//! UI state for the Rune Mac MVP, and the transitions its handlers and the
//! background updates share.

use std::collections::{HashMap, HashSet};
use std::sync::mpsc::{Receiver, Sender};

use rune::{Key, KeyEvent, TextEdit};

use crate::models::{
    CreateSessionInput, FileIndexEntry, InteractionRequest, InteractionResponse, Model,
    SessionInfo, SessionSnapshot, Settings, TranscriptMessage,
};
use crate::transcript::{self, Row, ToolItem};
use crate::worker::{Command, Update, file_key};

/// What the workspace shows: the launcher's tab, or an open session's.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Selection {
    Launcher,
    Session(String),
}

/// A file open as a tab in a session's tile.
pub struct FileTab {
    pub path: String,
    pub title: String,
}

pub struct OpenSession {
    pub info: Option<SessionInfo>,
    messages: Vec<TranscriptMessage>,
    servers: Vec<String>,
    pub rows: Vec<Row>,
    /// Estimated row heights for the virtual transcript, one per row.
    pub heights: Vec<f32>,
    pub pending: Vec<InteractionRequest>,
    /// The turn in progress, by id.
    pub turn: Option<String>,
    /// Whether the first snapshot has arrived.
    pub loaded: bool,
    pub files: Vec<FileTab>,
    /// The selected file tab, or `None` for the Agent tab.
    pub active_file: Option<usize>,
    /// Batches the person opened or closed, by row id.
    pub batches: HashMap<String, bool>,
    /// The call whose detail is open.
    pub open_call: Option<String>,
    /// The event stream and cursor of the snapshot on screen.
    cursor: (String, i64),
}

impl OpenSession {
    fn new() -> Self {
        Self {
            info: None,
            messages: Vec::new(),
            servers: Vec::new(),
            rows: Vec::new(),
            heights: Vec::new(),
            pending: Vec::new(),
            turn: None,
            loaded: false,
            files: Vec::new(),
            active_file: None,
            batches: HashMap::new(),
            open_call: None,
            cursor: (String::new(), 0),
        }
    }

    /// Whether `snapshot` is older than the one on screen. Requests answer in
    /// any order, so a snapshot read before a turn ended can arrive after one
    /// read later.
    fn outdated(&self, snapshot: &SessionSnapshot) -> bool {
        let (stream, cursor) = &self.cursor;
        self.loaded
            && !stream.is_empty()
            && *stream == snapshot.event_stream_id
            && snapshot.event_cursor < *cursor
    }

    fn apply(&mut self, snapshot: SessionSnapshot) {
        self.cursor = (snapshot.event_stream_id.clone(), snapshot.event_cursor);
        if let Some(info) = snapshot.session {
            self.info = Some(info);
        }
        self.messages = snapshot.messages;
        self.servers = snapshot
            .mcp_servers
            .into_iter()
            .map(|s| s.name)
            .filter(|n| !n.is_empty())
            .collect();
        self.pending = snapshot.pending_interactions;
        self.turn = snapshot.active_turn_id.filter(|id| !id.is_empty());
        self.loaded = true;
        self.rebuild();
    }

    fn rebuild(&mut self) {
        self.rows = transcript::rows(&self.messages, &self.servers, self.turn.is_some());
        self.measure();
    }

    fn measure(&mut self) {
        self.heights = self
            .rows
            .iter()
            .map(|row| estimate_height(row, self.batch_open(row), self.open_call.as_deref()))
            .collect();
    }

    /// Whether a batch row shows its calls.
    pub fn batch_open(&self, row: &Row) -> bool {
        let Row::Tools { id, items } = row else {
            return false;
        };
        let count = transcript::call_count(items);
        count == 1
            || self
                .batches
                .get(id)
                .copied()
                .unwrap_or(count <= transcript::COLLAPSE_THRESHOLD)
    }

    pub fn toggle_batch(&mut self, id: &str) {
        let Some(row) = self.rows.iter().find(|r| r.id() == id) else {
            return;
        };
        let open = self.batch_open(row);
        self.batches.insert(id.to_owned(), !open);
        self.measure();
    }

    pub fn toggle_call(&mut self, id: &str) {
        self.open_call = if self.open_call.as_deref() == Some(id) {
            None
        } else {
            Some(id.to_owned())
        };
        self.measure();
    }
}

#[derive(Default)]
pub struct FilePreview {
    pub content: Option<String>,
    pub error: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SheetMenu {
    Model,
    Thinking,
}

/// The New session sheet.
pub struct NewSession {
    pub cwd: TextEdit,
    pub name: TextEdit,
    pub model: String,
    pub thinking: String,
    pub temporary: bool,
    pub menu: Option<SheetMenu>,
    pub busy: bool,
    pub error: Option<String>,
}

/// The Open file palette over a session.
pub struct FilePalette {
    pub session: String,
    pub query: TextEdit,
    pub highlighted: usize,
}

pub struct App {
    pub status: String,
    pub connected: bool,
    pub sessions: Vec<SessionInfo>,
    /// What each busy session is doing, by id; an idle session has no entry.
    pub activity: HashMap<String, String>,
    /// Sessions whose turn ended while another tab was showing.
    pub finished: HashSet<String>,
    pub models: Vec<Model>,
    pub settings: Settings,
    /// The sessions open as tabs, in the order they opened.
    pub tabs: Vec<String>,
    pub selection: Selection,
    /// Whether the launcher has a tab in the sidebar.
    pub launcher: bool,
    /// Families closed in the sidebar, by their parent's id.
    pub collapsed: HashSet<String>,
    pub open: HashMap<String, OpenSession>,
    pub file_index: HashMap<String, Vec<FileIndexEntry>>,
    pub previews: HashMap<String, FilePreview>,
    pub search: TextEdit,
    pub launcher_highlight: usize,
    pub sheet: Option<NewSession>,
    pub palette: Option<FilePalette>,
    pub drafts: HashMap<String, TextEdit>,
    pub interaction_input: HashMap<String, TextEdit>,
    pub select_highlight: HashMap<String, usize>,
    /// The first option row a long select request shows.
    pub select_top: HashMap<String, usize>,
    /// The answer Enter gives a confirm request, where Tab moved it off the request's own.
    pub confirm_default: HashMap<String, bool>,
    /// Requests whose answer the server hasn't accepted yet, with their sessions.
    pub sending: HashMap<String, String>,
    /// The spinner's frame, an index into `SPINNER_FRAMES`.
    pub spinner: usize,
    /// A snapshot scene: the state is a fixture and no server is reached.
    pub offline: bool,
    pub updates: Receiver<Update>,
    pub update_tx: Sender<Update>,
    pub commands: Sender<Command>,
}

/// The ten Braille frames of Kit's spinner, as bit sets of a 2×4 dot cell.
/// The option rows a select request shows before it scrolls.
pub const SELECT_ROWS: usize = 6;
pub const SPINNER_FRAMES: [u8; 10] = [0x0b, 0x19, 0x39, 0x38, 0x3c, 0x34, 0x26, 0x27, 0x07, 0x0f];
pub const SPINNER_INTERVAL: f64 = 0.08;

impl App {
    pub fn new(
        updates: Receiver<Update>,
        update_tx: Sender<Update>,
        commands: Sender<Command>,
    ) -> Self {
        let mut search = TextEdit::new("");
        search.focused = true;
        Self {
            status: "Connecting to Kit Server…".into(),
            connected: false,
            sessions: Vec::new(),
            activity: HashMap::new(),
            finished: HashSet::new(),
            models: Vec::new(),
            settings: Settings::default(),
            tabs: Vec::new(),
            selection: Selection::Launcher,
            launcher: true,
            collapsed: HashSet::new(),
            open: HashMap::new(),
            file_index: HashMap::new(),
            previews: HashMap::new(),
            search,
            launcher_highlight: 0,
            sheet: None,
            palette: None,
            drafts: HashMap::new(),
            interaction_input: HashMap::new(),
            select_highlight: HashMap::new(),
            select_top: HashMap::new(),
            confirm_default: HashMap::new(),
            sending: HashMap::new(),
            spinner: 0,
            offline: false,
            updates,
            update_tx,
            commands,
        }
    }

    /// Another handle for the threads that deliver updates.
    pub fn updates_clone(&self) -> Sender<Update> {
        self.update_tx.clone()
    }

    /// Reloads the session list from the server.
    pub fn refresh(&mut self) {
        let _ = self.commands.send(Command::Refresh);
    }

    pub fn selected_session(&self) -> Option<&str> {
        match &self.selection {
            Selection::Session(id) => Some(id),
            Selection::Launcher => None,
        }
    }

    pub fn session_info(&self, id: &str) -> Option<&SessionInfo> {
        self.open
            .get(id)
            .and_then(|o| o.info.as_ref())
            .or_else(|| self.sessions.iter().find(|s| s.id == id))
    }

    pub fn title(&self, id: &str) -> String {
        self.session_info(id)
            .map(|s| s.title().to_owned())
            .unwrap_or_else(|| "Session".into())
    }

    pub fn running(&self, id: &str) -> bool {
        self.activity
            .get(id)
            .is_some_and(|status| status == "running")
            || self.open.get(id).is_some_and(|o| o.turn.is_some())
    }

    /// Whether a session waits on the person: an open request, or the server says so.
    pub fn waiting(&self, id: &str) -> bool {
        self.open.get(id).is_some_and(|o| !o.pending.is_empty())
            || self
                .activity
                .get(id)
                .is_some_and(|status| status == "awaitingResponse")
    }

    /// The open sessions that are not nested under another open session.
    pub fn roots(&self) -> Vec<&str> {
        self.tabs
            .iter()
            .map(String::as_str)
            .filter(|id| self.parent_tab(id).is_none())
            .collect()
    }

    /// The open sessions a session started, in tab order.
    pub fn children(&self, parent: &str) -> Vec<&str> {
        self.tabs
            .iter()
            .map(String::as_str)
            .filter(|id| self.parent_tab(id) == Some(parent))
            .collect()
    }

    fn parent_tab(&self, id: &str) -> Option<&str> {
        let parent = self.session_info(id)?.parent_session_id.as_deref()?;
        self.tabs
            .iter()
            .map(String::as_str)
            .find(|tab| *tab == parent)
    }

    pub fn open_session(&mut self, id: &str) {
        self.finished.remove(id);
        self.selection = Selection::Session(id.to_owned());
        self.launcher = false;
        self.sheet = None;
        self.palette = None;
        if self.tabs.iter().any(|tab| tab == id) {
            self.focus_composer(id);
            return;
        }
        self.tabs.push(id.to_owned());
        self.open
            .entry(id.to_owned())
            .or_insert_with(OpenSession::new);
        if let Some(parent) = self.parent_tab(id).map(str::to_owned) {
            self.collapsed.remove(&parent);
        }
        self.focus_composer(id);
        let _ = self.commands.send(Command::OpenSession(id.to_owned()));
    }

    fn focus_composer(&mut self, id: &str) {
        for (session, draft) in &mut self.drafts {
            draft.focused = session == id;
        }
        self.drafts
            .entry(id.to_owned())
            .or_insert_with(|| TextEdit::new(""))
            .focused = true;
        self.search.focused = false;
    }

    /// Shows the launcher in its own tab.
    pub fn show_launcher(&mut self) {
        self.launcher = true;
        self.selection = Selection::Launcher;
        self.search.focused = true;
        self.launcher_highlight = 0;
        self.refresh();
    }

    pub fn toggle_family(&mut self, id: &str) {
        if !self.collapsed.remove(id) {
            self.collapsed.insert(id.to_owned());
        }
    }

    /// Closes what is in front: a sheet or palette, the selected file tab, or the selected session tab.
    pub fn close_front(&mut self) {
        if self.dismiss_overlay() {
            return;
        }
        match self.selection.clone() {
            Selection::Launcher => {
                if let Some(last) = self.tabs.last().cloned() {
                    self.open_session(&last);
                }
            }
            Selection::Session(id) => {
                let file = self.open.get(&id).and_then(|o| o.active_file);
                match file {
                    Some(index) => self.close_file(&id, index),
                    None => self.close_session(&id),
                }
            }
        }
    }

    /// Closes the menu, palette or sheet in front; false when there is none.
    pub fn dismiss_overlay(&mut self) -> bool {
        if let Some(sheet) = self.sheet.as_mut() {
            if sheet.menu.take().is_none() {
                self.sheet = None;
            }
            return true;
        }
        self.palette.take().is_some()
    }

    pub fn close_session(&mut self, id: &str) {
        let Some(index) = self.tabs.iter().position(|tab| tab == id) else {
            return;
        };
        self.tabs.remove(index);
        for request in self
            .open
            .remove(id)
            .map(|open| open.pending)
            .unwrap_or_default()
        {
            self.interaction_input.remove(&request.id);
            self.select_highlight.remove(&request.id);
            self.select_top.remove(&request.id);
            self.confirm_default.remove(&request.id);
        }
        self.drafts.remove(id);
        self.finished.remove(id);
        // An answer still on its way has no dock to unlock, so nothing waits on it.
        self.sending.retain(|_, session| session != id);
        let _ = self.commands.send(Command::CloseSession(id.to_owned()));
        if self.selection == Selection::Session(id.to_owned()) {
            match self
                .tabs
                .get(index.min(self.tabs.len().saturating_sub(1)))
                .cloned()
            {
                Some(next) => self.open_session(&next),
                None => self.show_launcher(),
            }
        }
    }

    pub fn open_file(&mut self, session: &str, path: &str) {
        self.palette = None;
        let Some(open) = self.open.get_mut(session) else {
            return;
        };
        if let Some(index) = open.files.iter().position(|f| f.path == path) {
            open.active_file = Some(index);
            return;
        }
        let title = path.rsplit('/').next().unwrap_or(path).to_owned();
        open.files.push(FileTab {
            path: path.to_owned(),
            title,
        });
        open.active_file = Some(open.files.len() - 1);
        let _ = self.commands.send(Command::OpenFile {
            session: session.to_owned(),
            path: path.to_owned(),
        });
    }

    /// Opens the file a tool call names, when the session's workspace holds it.
    pub fn open_recorded_file(&mut self, session: &str, recorded: &str) {
        let cwd = self
            .session_info(session)
            .map(|s| s.cwd.clone())
            .unwrap_or_default();
        if let Some(path) = workspace_path(recorded, &cwd) {
            self.open_file(session, &path);
        }
    }

    pub fn select_file(&mut self, session: &str, index: Option<usize>) {
        if let Some(open) = self.open.get_mut(session) {
            open.active_file = index.filter(|i| *i < open.files.len());
        }
    }

    pub fn close_file(&mut self, session: &str, index: usize) {
        let Some(open) = self.open.get_mut(session) else {
            return;
        };
        if index >= open.files.len() {
            return;
        }
        let file = open.files.remove(index);
        self.previews.remove(&file_key(session, &file.path));
        open.active_file =
            match open.active_file {
                Some(active) if active == index => index
                    .checked_sub(1)
                    .or(if open.files.is_empty() { None } else { Some(0) }),
                Some(active) if active > index => Some(active - 1),
                other => other,
            };
    }

    pub fn show_palette(&mut self) {
        let Some(session) = self.selected_session().map(str::to_owned) else {
            return;
        };
        let mut query = TextEdit::new("");
        query.focused = true;
        self.palette = Some(FilePalette {
            session,
            query,
            highlighted: 0,
        });
    }

    /// The palette's matches: workspace files whose path contains every word typed.
    pub fn palette_matches(&self) -> Vec<&FileIndexEntry> {
        let Some(palette) = &self.palette else {
            return Vec::new();
        };
        let Some(entries) = self.file_index.get(&palette.session) else {
            return Vec::new();
        };
        let query = palette.query.text.to_lowercase();
        let words: Vec<&str> = query.split_whitespace().collect();
        let mut matches: Vec<&FileIndexEntry> = entries
            .iter()
            .filter(|e| !e.is_dir)
            .filter(|e| {
                let path = e.path.to_lowercase();
                words.iter().all(|w| path.contains(w))
            })
            .collect();
        // A match in the file's name comes before one only in its folders.
        if let Some(first) = words.first() {
            matches.sort_by_key(|e| {
                let name = e.path.rsplit('/').next().unwrap_or(&e.path).to_lowercase();
                (
                    !name.starts_with(first),
                    !name.contains(first),
                    e.path.len(),
                )
            });
        }
        matches.truncate(60);
        matches
    }

    pub fn move_palette(&mut self, delta: isize) {
        let count = self.palette_matches().len();
        if let Some(palette) = self.palette.as_mut() {
            palette.highlighted = step(palette.highlighted, delta, count);
        }
    }

    pub fn accept_palette(&mut self) {
        let Some(palette) = &self.palette else { return };
        let session = palette.session.clone();
        let Some(path) = self
            .palette_matches()
            .get(palette.highlighted)
            .map(|e| e.path.clone())
        else {
            return;
        };
        self.open_file(&session, &path);
    }

    /// The launcher's sessions: those doing something, then the rest newest first.
    pub fn launcher_sessions(&self) -> (Vec<&SessionInfo>, Vec<&SessionInfo>) {
        let query = self.search.text.trim().to_lowercase();
        let matches = |s: &&SessionInfo| {
            query.is_empty()
                || s.title().to_lowercase().contains(&query)
                || s.cwd.to_lowercase().contains(&query)
        };
        let (mut active, mut recent): (Vec<&SessionInfo>, Vec<&SessionInfo>) = self
            .sessions
            .iter()
            .filter(matches)
            .partition(|s| self.activity.contains_key(&s.id));
        active.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
        recent.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
        if query.is_empty() {
            recent.truncate(12);
        }
        (active, recent)
    }

    pub fn move_launcher(&mut self, delta: isize) {
        let (active, recent) = self.launcher_sessions();
        let count = active.len() + recent.len();
        self.launcher_highlight = step(self.launcher_highlight, delta, count);
    }

    pub fn accept_launcher(&mut self) {
        let (active, recent) = self.launcher_sessions();
        let id = active
            .iter()
            .chain(recent.iter())
            .nth(self.launcher_highlight)
            .map(|s| s.id.clone());
        if let Some(id) = id {
            self.open_session(&id);
        }
    }

    pub fn begin_new_session(&mut self) {
        let cwd = self
            .selected_session()
            .and_then(|id| self.session_info(id))
            .map(|s| home_relative(&s.cwd))
            .unwrap_or_else(|| "~".into());
        let mut cwd_edit = TextEdit::new(cwd);
        cwd_edit.focused = true;
        self.search.focused = false;
        let model = self
            .settings
            .new_session_model
            .clone()
            .or_else(|| self.settings.default_model.clone())
            .or_else(|| {
                self.models
                    .iter()
                    .find(|m| m.available)
                    .map(|m| m.id.clone())
            })
            .unwrap_or_default();
        let thinking = self
            .settings
            .new_session_thinking_level
            .clone()
            .unwrap_or_else(|| "medium".into());
        self.sheet = Some(NewSession {
            cwd: cwd_edit,
            name: TextEdit::new(""),
            model,
            thinking,
            temporary: false,
            menu: None,
            busy: false,
            error: None,
        });
        let _ = self.commands.send(Command::LoadCatalog);
    }

    /// The thinking levels the sheet's model offers.
    pub fn sheet_levels(&self) -> Vec<String> {
        let Some(sheet) = &self.sheet else {
            return Vec::new();
        };
        self.models
            .iter()
            .find(|m| m.id == sheet.model)
            .map(|m| m.thinking_levels.clone())
            .unwrap_or_default()
    }

    pub fn choose_model(&mut self, id: &str) {
        let levels = self
            .models
            .iter()
            .find(|m| m.id == id)
            .map(|m| m.thinking_levels.clone())
            .unwrap_or_default();
        if let Some(sheet) = self.sheet.as_mut() {
            sheet.model = id.to_owned();
            sheet.menu = None;
            if !levels.is_empty() && !levels.contains(&sheet.thinking) {
                sheet.thinking = if levels.iter().any(|l| l == "medium") {
                    "medium".into()
                } else {
                    levels[0].clone()
                };
            }
        }
    }

    pub fn create_session(&mut self) {
        let Some(sheet) = self.sheet.as_mut() else {
            return;
        };
        let cwd = expand_home(sheet.cwd.text.trim());
        if cwd.is_empty() || sheet.busy {
            return;
        }
        sheet.busy = true;
        sheet.error = None;
        sheet.menu = None;
        let name = sheet.name.text.trim().to_owned();
        let input = CreateSessionInput {
            cwd,
            name: Some(name).filter(|n| !n.is_empty()),
            model: Some(sheet.model.clone()).filter(|m| !m.is_empty()),
            thinking_level: Some(sheet.thinking.clone()).filter(|t| !t.is_empty()),
            temporary: sheet.temporary.then_some(true),
        };
        let _ = self.commands.send(Command::CreateSession(input));
    }

    pub fn send(&mut self) {
        let Some(session) = self.selected_session().map(str::to_owned) else {
            return;
        };
        let Some(draft) = self.drafts.get_mut(&session) else {
            return;
        };
        let text = draft.text.trim().to_owned();
        if text.is_empty() {
            return;
        }
        draft.text.clear();
        draft.anchor = 0;
        draft.focus = 0;
        let _ = self.commands.send(Command::SendPrompt { session, text });
    }

    /// Asks the server to stop the selected session's turn.
    pub fn stop(&mut self) {
        let Some(session) = self.selected_session().map(str::to_owned) else {
            return;
        };
        let Some(turn) = self.open.get(&session).and_then(|o| o.turn.clone()) else {
            return;
        };
        let _ = self.commands.send(Command::Abort { session, turn });
    }

    /// Sends one answer; a request takes one, so further answers wait for the server's word.
    pub fn reply(&mut self, session: &str, interaction: &str, response: InteractionResponse) {
        if self
            .sending
            .insert(interaction.to_owned(), session.to_owned())
            .is_some()
        {
            return;
        }
        let _ = self.commands.send(Command::Respond {
            session: session.to_owned(),
            interaction: interaction.to_owned(),
            response,
        });
    }

    pub fn reply_confirm(&mut self, session: &str, interaction: &str, confirmed: bool) {
        self.reply(
            session,
            interaction,
            InteractionResponse {
                request_id: interaction.to_owned(),
                confirmed: Some(confirmed),
                ..Default::default()
            },
        );
    }

    pub fn reply_option(&mut self, session: &str, interaction: &str, option: &str) {
        self.reply(
            session,
            interaction,
            InteractionResponse {
                request_id: interaction.to_owned(),
                selected_option_id: Some(option.to_owned()),
                ..Default::default()
            },
        );
    }

    pub fn reply_input(&mut self, session: &str, interaction: &str) {
        let value = self
            .interaction_input
            .get(interaction)
            .map(|e| e.text.clone())
            .unwrap_or_default();
        self.reply(
            session,
            interaction,
            InteractionResponse {
                request_id: interaction.to_owned(),
                value: Some(value),
                ..Default::default()
            },
        );
    }

    /// The answer Enter gives a confirm request, which its primary button shows:
    /// the one Tab moved to, else the request's default, else yes.
    pub fn confirm_choice(&self, interaction: &InteractionRequest) -> bool {
        self.confirm_default
            .get(&interaction.id)
            .copied()
            .or(interaction.default_value)
            .unwrap_or(true)
    }

    /// The rows of a select request's options the dock shows: all of a short
    /// list, else `SELECT_ROWS` of them from where the highlight last scrolled it.
    pub fn select_window(&self, request: &InteractionRequest) -> std::ops::Range<usize> {
        let count = request.options.len();
        if count <= SELECT_ROWS {
            return 0..count;
        }
        let top = self
            .select_top
            .get(&request.id)
            .copied()
            .unwrap_or(0)
            .min(count - SELECT_ROWS);
        top..top + SELECT_ROWS
    }

    /// Highlights a select request's option, scrolling a long list to show it.
    pub fn highlight_option(&mut self, request: &InteractionRequest, index: usize) {
        let Some(last) = request.options.len().checked_sub(1) else {
            return;
        };
        let index = index.min(last);
        let window = self.select_window(request);
        if index < window.start {
            self.select_top.insert(request.id.clone(), index);
        } else if index >= window.end {
            self.select_top
                .insert(request.id.clone(), index + 1 - SELECT_ROWS);
        }
        self.select_highlight.insert(request.id.clone(), index);
    }

    /// Answers the front session's request from the keyboard: y, n, Enter and
    /// Tab for a confirm; a row's letter, the arrows and Enter for a select;
    /// Esc cancels any. An input's field takes its other keys.
    pub fn dock_key(&mut self, event: &KeyEvent) -> bool {
        if self.sheet.is_some()
            || self.palette.is_some()
            || event.mods.cmd
            || event.mods.ctrl
            || event.mods.alt
        {
            return false;
        }
        let Selection::Session(session) = self.selection.clone() else {
            return false;
        };
        let Some(open) = self
            .open
            .get(&session)
            .filter(|open| open.active_file.is_none())
        else {
            return false;
        };
        let Some(request) = open.pending.first().cloned() else {
            return false;
        };
        if self.sending.contains_key(&request.id) {
            return false;
        }
        if event.key == Key::Escape {
            self.reply_cancel(&session, &request.id);
            return true;
        }
        let letter = match &event.key {
            Key::Text(text) if text.len() == 1 => {
                text.chars().next().map(|c| c.to_ascii_lowercase())
            }
            _ => None,
        };
        match request.kind.as_str() {
            "confirm" => match (&event.key, letter) {
                (_, Some('y')) => self.reply_confirm(&session, &request.id, true),
                (_, Some('n')) => self.reply_confirm(&session, &request.id, false),
                (Key::Enter, _) => {
                    self.reply_confirm(&session, &request.id, self.confirm_choice(&request))
                }
                (Key::Tab, _) => {
                    let moved = !self.confirm_choice(&request);
                    self.confirm_default.insert(request.id.clone(), moved);
                }
                _ => return false,
            },
            "select" if !request.options.is_empty() => {
                let last = request.options.len() - 1;
                let at = self
                    .select_highlight
                    .get(&request.id)
                    .copied()
                    .unwrap_or(0)
                    .min(last);
                // The first 26 rows show a letter; the rest take the arrows and Enter.
                let lettered = letter
                    .filter(char::is_ascii_lowercase)
                    .map(|c| (c as u8 - b'a') as usize)
                    .filter(|i| *i <= last);
                match (&event.key, lettered) {
                    (_, Some(index)) => {
                        self.reply_option(&session, &request.id, &request.options[index].id)
                    }
                    (Key::Enter, _) => {
                        self.reply_option(&session, &request.id, &request.options[at].id)
                    }
                    (Key::Down, _) => self.highlight_option(&request, at + 1),
                    (Key::Up, _) => self.highlight_option(&request, at.saturating_sub(1)),
                    _ => return false,
                }
            }
            _ => return false,
        }
        true
    }

    pub fn reply_cancel(&mut self, session: &str, interaction: &str) {
        self.reply(
            session,
            interaction,
            InteractionResponse {
                request_id: interaction.to_owned(),
                cancelled: Some(true),
                ..Default::default()
            },
        );
    }

    /// Whether anything on screen spins.
    pub fn spinning(&self) -> bool {
        self.tabs.iter().any(|id| self.running(id))
            || (self.selection == Selection::Launcher
                && self.sessions.iter().any(|s| self.running(&s.id)))
            || self.sheet.as_ref().is_some_and(|s| s.busy)
            || !self.sending.is_empty()
    }

    pub fn poll(&mut self, now: f64) -> bool {
        let mut changed = false;
        while let Ok(update) = self.updates.try_recv() {
            self.apply(update);
            changed = true;
        }
        if self.spinning() {
            let frame = (now.max(0.0) / SPINNER_INTERVAL) as usize % SPINNER_FRAMES.len();
            if frame != self.spinner {
                self.spinner = frame;
                changed = true;
            }
        }
        changed
    }

    pub(crate) fn apply(&mut self, update: Update) {
        match update {
            Update::Ready(label) => {
                self.connected = true;
                self.status = label;
            }
            Update::ConnectFailed(error) => {
                self.connected = false;
                self.status = error;
            }
            Update::Sessions(sessions) => self.sessions = sessions,
            Update::Activity(entries) => {
                let next: HashMap<String, String> = entries
                    .into_iter()
                    .map(|e| (e.session_id, e.status))
                    .collect();
                for id in self.activity.keys() {
                    let ended = !next.contains_key(id);
                    if ended
                        && self.tabs.contains(id)
                        && self.selection != Selection::Session(id.clone())
                    {
                        self.finished.insert(id.clone());
                    }
                }
                self.activity = next;
            }
            Update::Models(models) => self.models = models,
            Update::Settings(settings) => {
                if let Some(sheet) = self.sheet.as_mut() {
                    if sheet.model.is_empty() {
                        sheet.model = settings
                            .new_session_model
                            .clone()
                            .or_else(|| settings.default_model.clone())
                            .unwrap_or_default();
                    }
                }
                self.settings = settings;
            }
            Update::Snapshot(snapshot) => {
                let id = snapshot
                    .session
                    .as_ref()
                    .map(|s| s.id.clone())
                    .unwrap_or_default();
                let Some(entry) = self.open.get_mut(&id) else {
                    return;
                };
                if entry.outdated(&snapshot) {
                    return;
                }
                entry.apply(snapshot);
                if let Some(info) = entry.info.clone() {
                    match self.sessions.iter_mut().find(|s| s.id == id) {
                        Some(existing) => *existing = info,
                        None => self.sessions.push(info),
                    }
                }
                // An answer is accepted once its request stops waiting.
                let pending = &self.open[&id].pending;
                self.sending.retain(|interaction, session| {
                    *session != id || pending.iter().any(|p| p.id == *interaction)
                });
                for interaction in &self.open[&id].pending {
                    if interaction.kind == "input" {
                        self.interaction_input
                            .entry(interaction.id.clone())
                            .or_insert_with(|| {
                                let mut edit = TextEdit::new(
                                    interaction.initial_value.clone().unwrap_or_default(),
                                );
                                edit.focused = true;
                                edit
                            });
                    }
                }
            }
            Update::FileIndex {
                session,
                entries,
                error,
            } => {
                if let Some(error) = error {
                    self.status = error;
                }
                self.file_index.insert(session, entries);
            }
            Update::File { key, content } => {
                let preview = self.previews.entry(key).or_default();
                match content {
                    Ok(text) => {
                        preview.content = Some(text);
                        preview.error = None;
                    }
                    Err(error) => preview.error = Some(error),
                }
            }
            Update::Created(info) => {
                let id = info.id.clone();
                self.sessions.retain(|s| s.id != id);
                self.sessions.insert(0, info);
                self.sheet = None;
                self.open_session(&id);
            }
            Update::CreateFailed(error) => {
                if let Some(sheet) = self.sheet.as_mut() {
                    sheet.busy = false;
                    sheet.error = Some(error);
                }
            }
            Update::RespondFailed { interaction, error } => {
                self.sending.remove(&interaction);
                self.status = error;
            }
            Update::Responded { interaction } => {
                self.sending.remove(&interaction);
            }
            Update::PromptFailed {
                session,
                text,
                error,
            } => {
                self.status = error;
                // The prompt goes back in front of whatever was typed since.
                if let Some(draft) = self.drafts.get_mut(&session) {
                    let typed = std::mem::take(&mut draft.text);
                    draft.text = if typed.trim().is_empty() {
                        text
                    } else {
                        format!("{text}\n{typed}")
                    };
                    draft.anchor = draft.text.len();
                    draft.focus = draft.text.len();
                }
            }
            Update::Error(error) => self.status = error,
        }
    }
}

fn step(index: usize, delta: isize, count: usize) -> usize {
    if count == 0 {
        return 0;
    }
    (index as isize + delta).clamp(0, count as isize - 1) as usize
}

pub fn preview_key(session: &str, path: &str) -> String {
    file_key(session, path)
}

fn home() -> String {
    std::env::var("HOME").unwrap_or_default()
}

/// A path with the home directory written `~`, as the session bar shows it.
pub fn home_relative(path: &str) -> String {
    home_relative_to(path, &home())
}

fn home_relative_to(path: &str, home: &str) -> String {
    if path == home && !home.is_empty() {
        return "~".into();
    }
    match path.strip_prefix(home) {
        Some(rest) if home.len() > 1 && rest.starts_with('/') => format!("~{rest}"),
        _ => path.to_owned(),
    }
}

fn expand_home(path: &str) -> String {
    if path == "~" {
        return home();
    }
    match path.strip_prefix("~/") {
        Some(rest) => format!("{}/{rest}", home()),
        None => path.to_owned(),
    }
}

/// A recorded path as the workspace names it: relative to `cwd`, or `None`
/// when it lies outside it.
pub fn workspace_path(path: &str, cwd: &str) -> Option<String> {
    if path.is_empty() {
        return None;
    }
    if !path.starts_with('/') {
        let clean = path.strip_prefix("./").unwrap_or(path);
        return (!clean.starts_with("../") && clean != "..").then(|| clean.to_owned());
    }
    let rest = path.strip_prefix(cwd.trim_end_matches('/'))?;
    rest.strip_prefix('/')
        .filter(|r| !r.is_empty())
        .map(str::to_owned)
}

/// Seconds since the Unix epoch of an RFC 3339 UTC timestamp, such as the
/// server's `updatedAt`.
pub fn parse_time(text: &str) -> Option<i64> {
    let (date, time) = text.split_once('T')?;
    let mut d = date.split('-').map(|p| p.parse::<i64>().ok());
    let (year, month, day) = (d.next()??, d.next()??, d.next()??);
    let clock: String = time
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == ':')
        .collect();
    let mut t = clock.split(':').map(|p| p.parse::<i64>().ok());
    let (hour, minute, second) = (t.next()??, t.next()??, t.next().flatten().unwrap_or(0));
    // Days from civil, after Howard Hinnant.
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    Some((era * 146_097 + doe - 719_468) * 86_400 + hour * 3600 + minute * 60 + second)
}

/// How long ago `then` was, as the launcher writes it.
pub fn relative_time(then: i64, now: i64) -> String {
    let seconds = (now - then).max(0);
    let (minutes, hours, days) = (seconds / 60, seconds / 3600, seconds / 86_400);
    match () {
        _ if minutes < 1 => "just now".into(),
        _ if minutes < 60 => format!("{minutes} min ago"),
        _ if hours < 24 => format!("{hours} hr ago"),
        _ if days < 2 => "yesterday".into(),
        _ if days < 7 => format!("{days} days ago"),
        _ if days < 14 => "last week".into(),
        _ if days < 60 => format!("{} weeks ago", days / 7),
        _ => format!("{} months ago", days / 30),
    }
}

/// A cheap content-based height estimate for a transcript row. Exact heights
/// come from the row itself once mounted; this only sizes the virtual list.
fn estimate_height(row: &Row, batch_open: bool, open_call: Option<&str>) -> f32 {
    const GAP: f32 = 20.0;
    let wrapped = |text: &str, per_line: usize| -> f32 {
        text.lines()
            .map(|line| (line.chars().count() / per_line + 1) as f32)
            .sum::<f32>()
            .max(1.0)
    };
    let body = match row {
        Row::User { text, .. } => wrapped(text, 96) * 22.0 + 36.0,
        Row::Prose { text, .. } => {
            wrapped(text, 100) * 22.0 + text.matches("\n\n").count() as f32 * 10.0
        }
        Row::Context { .. } => 30.0,
        Row::Error { text, .. } => wrapped(text, 100) * 18.0,
        Row::Tools { items, .. } => {
            let count = transcript::call_count(items);
            let header = if count > 1 { 26.0 } else { 0.0 };
            if !batch_open {
                header
            } else {
                header
                    + items
                        .iter()
                        .map(|item| match item {
                            ToolItem::Thinking(text) => wrapped(text, 90) * 22.0 + 8.0,
                            ToolItem::Call(call) if open_call == Some(call.id.as_str()) => {
                                30.0 + (call.output.lines().count().min(40) as f32) * 18.0 + 24.0
                            }
                            ToolItem::Call(_) => 30.0,
                        })
                        .sum::<f32>()
            }
        }
    };
    (body + GAP).clamp(24.0, 4000.0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ActivityEntry;

    fn app() -> App {
        let (update_tx, update_rx) = std::sync::mpsc::channel();
        let (command_tx, command_rx) = std::sync::mpsc::channel();
        // Keep the receiver alive so sends succeed for the test's length.
        std::mem::forget(command_rx);
        App::new(update_rx, update_tx, command_tx)
    }

    fn session(id: &str, parent: Option<&str>) -> SessionInfo {
        SessionInfo {
            id: id.into(),
            name: Some(id.into()),
            parent_session_id: parent.map(str::to_owned),
            ..Default::default()
        }
    }

    #[test]
    fn the_app_starts_on_the_launcher_and_opening_a_session_replaces_its_tab() {
        let mut app = app();
        assert_eq!(
            (app.selection.clone(), app.launcher),
            (Selection::Launcher, true)
        );
        app.open_session("a");
        app.open_session("a");
        assert_eq!(app.tabs, vec!["a"]);
        assert_eq!(
            (app.selection.clone(), app.launcher),
            (Selection::Session("a".into()), false)
        );
    }

    #[test]
    fn a_child_session_nests_under_its_open_parent_only() {
        let mut app = app();
        app.sessions = vec![
            session("parent", None),
            session("child", Some("parent")),
            session("orphan", Some("closed")),
        ];
        for id in ["child", "orphan", "parent"] {
            app.open_session(id);
        }
        assert_eq!(app.roots(), vec!["orphan", "parent"]);
        assert_eq!(app.children("parent"), vec!["child"]);
    }

    #[test]
    fn a_file_tab_opens_beside_the_agent_tab_and_closes_back_to_it() {
        let mut app = app();
        app.open_session("a");
        app.open_file("a", "docs/README.md");
        app.open_file("a", "docs/README.md");
        let open = &app.open["a"];
        assert_eq!(
            (
                open.files.len(),
                open.active_file,
                open.files[0].title.as_str()
            ),
            (1, Some(0), "README.md")
        );
        app.close_front();
        assert_eq!(
            (app.open["a"].files.len(), app.open["a"].active_file),
            (0, None)
        );
        assert_eq!(app.tabs, vec!["a"]);
    }

    #[test]
    fn closing_the_last_session_returns_to_the_launcher() {
        let mut app = app();
        app.open_session("a");
        app.close_front();
        assert!(app.tabs.is_empty() && !app.open.contains_key("a"));
        assert_eq!(
            (app.selection.clone(), app.launcher),
            (Selection::Launcher, true)
        );
    }

    #[test]
    fn a_snapshot_records_pending_interactions_and_builds_rows() {
        let mut app = app();
        app.open_session("a");
        let snapshot: SessionSnapshot = serde_json::from_value(serde_json::json!({
            "session": {"id": "a", "cwd": "/tmp", "name": "A session", "model": "m", "thinkingLevel": "low"},
            "messages": [{"id": "m1", "role": "user", "content": [{"kind": "text", "text": "Hello"}]}],
            "pendingInteractions": [{"id": "i1", "sessionId": "a", "kind": "confirm", "title": "Run it?"}]
        }))
        .unwrap();
        app.apply(Update::Snapshot(snapshot));
        assert_eq!(app.title("a"), "A session");
        assert_eq!(
            (
                app.open["a"].rows.len(),
                app.open["a"].heights.len(),
                app.open["a"].pending.len()
            ),
            (1, 1, 1)
        );
        assert!(app.waiting("a"));
    }

    #[test]
    fn a_turn_that_ends_in_a_background_tab_marks_it_finished_until_it_is_opened() {
        let mut app = app();
        app.open_session("a");
        app.open_session("b");
        app.apply(Update::Activity(vec![ActivityEntry {
            session_id: "a".into(),
            status: "running".into(),
        }]));
        assert!(app.running("a") && app.finished.is_empty());
        app.apply(Update::Activity(Vec::new()));
        assert!(app.finished.contains("a"));
        app.open_session("a");
        assert!(app.finished.is_empty());
    }

    /// An app whose front session waits on `request`, and the commands it sends.
    fn asking(request: serde_json::Value) -> (App, Receiver<Command>) {
        let (update_tx, update_rx) = std::sync::mpsc::channel();
        let (command_tx, command_rx) = std::sync::mpsc::channel();
        let mut app = App::new(update_rx, update_tx, command_tx);
        app.open_session("a");
        app.apply(Update::Snapshot(
            serde_json::from_value(
                serde_json::json!({"session": {"id": "a"}, "pendingInteractions": [request]}),
            )
            .unwrap(),
        ));
        // Opening the session asked for its data; the test reads what follows.
        while command_rx.try_recv().is_ok() {}
        (app, command_rx)
    }

    fn press(key: Key) -> KeyEvent {
        KeyEvent {
            key,
            mods: Default::default(),
        }
    }

    /// The answer the app sent, as the server reads it.
    fn sent(commands: &Receiver<Command>) -> Option<serde_json::Value> {
        match commands.try_recv() {
            Ok(Command::Respond { response, .. }) => Some(serde_json::to_value(response).unwrap()),
            _ => None,
        }
    }

    /// The answer the app sent, which the server then refuses, so the request takes another.
    fn answer(app: &mut App, commands: &Receiver<Command>) -> Option<serde_json::Value> {
        app.sending.clear();
        sent(commands)
    }

    #[test]
    fn a_confirm_takes_y_and_n_and_enter_gives_the_default_that_tab_moves() {
        let request = serde_json::json!({"id": "i", "kind": "confirm", "title": "Push?", "defaultValue": false});
        let (mut app, commands) = asking(request.clone());
        assert!(app.dock_key(&press(Key::Text("y".into()))));
        assert_eq!(
            answer(&mut app, &commands),
            Some(serde_json::json!({"requestId": "i", "confirmed": true}))
        );
        assert!(app.dock_key(&press(Key::Text("N".into()))));
        assert_eq!(
            answer(&mut app, &commands),
            Some(serde_json::json!({"requestId": "i", "confirmed": false}))
        );

        assert!(app.dock_key(&press(Key::Enter)));
        assert_eq!(
            answer(&mut app, &commands),
            Some(serde_json::json!({"requestId": "i", "confirmed": false}))
        );
        assert!(app.dock_key(&press(Key::Tab)));
        assert!(app.dock_key(&press(Key::Enter)));
        assert_eq!(
            answer(&mut app, &commands),
            Some(serde_json::json!({"requestId": "i", "confirmed": true}))
        );

        assert!(!app.dock_key(&press(Key::Text("x".into()))));
        assert_eq!(answer(&mut app, &commands), None);
    }

    #[test]
    fn a_select_takes_a_rows_letter_or_enter_on_the_row_the_arrows_reach() {
        let request = serde_json::json!({"id": "i", "kind": "select", "title": "Which?",
            "options": [{"id": "patch", "label": "Patch"}, {"id": "minor", "label": "Minor"}, {"id": "major", "label": "Major"}]});
        let (mut app, commands) = asking(request);
        assert!(app.dock_key(&press(Key::Text("c".into()))));
        assert_eq!(
            answer(&mut app, &commands),
            Some(serde_json::json!({"requestId": "i", "selectedOptionId": "major"}))
        );
        assert!(!app.dock_key(&press(Key::Text("d".into()))));

        for key in [Key::Down, Key::Down, Key::Down, Key::Up] {
            assert!(app.dock_key(&press(key)));
        }
        assert!(app.dock_key(&press(Key::Enter)));
        assert_eq!(
            answer(&mut app, &commands),
            Some(serde_json::json!({"requestId": "i", "selectedOptionId": "minor"}))
        );
    }

    #[test]
    fn a_long_select_shows_six_rows_and_scrolls_to_keep_the_highlight_in_them() {
        let options: Vec<_> = (0..11)
            .map(|i| serde_json::json!({"id": format!("o{i}"), "label": format!("Option {i}")}))
            .collect();
        let (mut app, commands) = asking(
            serde_json::json!({"id": "i", "kind": "select", "title": "Which?", "options": options}),
        );
        let request = app.open["a"].pending[0].clone();
        assert_eq!(app.select_window(&request), 0..6);
        for _ in 0..7 {
            assert!(app.dock_key(&press(Key::Down)));
        }
        assert_eq!(
            (app.select_highlight["i"], app.select_window(&request)),
            (7, 2..8)
        );
        for _ in 0..6 {
            assert!(app.dock_key(&press(Key::Up)));
        }
        assert_eq!(
            (app.select_highlight["i"], app.select_window(&request)),
            (1, 1..7)
        );
        for _ in 0..20 {
            assert!(app.dock_key(&press(Key::Down)));
        }
        assert_eq!(
            (app.select_highlight["i"], app.select_window(&request)),
            (10, 5..11)
        );
        assert!(app.dock_key(&press(Key::Enter)));
        assert_eq!(
            answer(&mut app, &commands),
            Some(serde_json::json!({"requestId": "i", "selectedOptionId": "o10"}))
        );
    }

    #[test]
    fn a_request_takes_one_answer_until_the_server_refuses_it_and_esc_cancels() {
        let request = serde_json::json!({"id": "i", "kind": "confirm", "title": "Push?"});
        let (mut app, commands) = asking(request.clone());
        assert!(app.dock_key(&press(Key::Text("y".into()))));
        assert!(app.spinning());
        assert!(!app.dock_key(&press(Key::Text("n".into()))));
        app.reply_confirm("a", "i", false);
        assert_eq!(
            sent(&commands),
            Some(serde_json::json!({"requestId": "i", "confirmed": true}))
        );
        assert_eq!(sent(&commands), None);

        app.apply(Update::RespondFailed {
            interaction: "i".into(),
            error: "409 Conflict".into(),
        });
        assert_eq!(
            (app.sending.len(), app.status.as_str()),
            (0, "409 Conflict")
        );
        assert!(app.dock_key(&press(Key::Escape)));
        assert_eq!(
            sent(&commands),
            Some(serde_json::json!({"requestId": "i", "cancelled": true}))
        );

        // The request is gone from the next snapshot, so its answer was accepted.
        app.apply(Update::Snapshot(
            serde_json::from_value(serde_json::json!({"session": {"id": "a"}})).unwrap(),
        ));
        assert!(app.sending.is_empty() && !app.spinning());
    }

    #[test]
    fn an_answer_unlocks_when_the_server_takes_it_or_its_session_closes() {
        let request = serde_json::json!({"id": "i", "kind": "confirm", "title": "Push?"});
        let (mut app, _commands) = asking(request.clone());
        app.reply_confirm("a", "i", true);
        assert!(app.spinning());
        app.apply(Update::Responded {
            interaction: "i".into(),
        });
        assert!(app.sending.is_empty() && !app.spinning());

        let (mut app, _commands) = asking(request);
        app.dock_key(&press(Key::Tab));
        app.reply_confirm("a", "i", true);
        app.close_session("a");
        assert!(app.sending.is_empty() && app.confirm_default.is_empty() && !app.spinning());
    }

    #[test]
    fn a_snapshot_older_than_the_one_on_screen_is_dropped() {
        let mut app = app();
        app.open_session("a");
        let snapshot = |cursor: i64, turn: Option<&str>, stream: &str| -> SessionSnapshot {
            serde_json::from_value(serde_json::json!({
                "session": {"id": "a"}, "activeTurnId": turn, "eventStreamId": stream, "eventCursor": cursor
            }))
            .unwrap()
        };
        app.apply(Update::Snapshot(snapshot(8, Some("turn_1"), "stream_1")));
        app.apply(Update::Snapshot(snapshot(12, None, "stream_1")));
        // Read while the turn ran, delivered after it ended.
        app.apply(Update::Snapshot(snapshot(9, Some("turn_1"), "stream_1")));
        assert_eq!(app.open["a"].turn, None);
        // Another stream counts from its own start.
        app.apply(Update::Snapshot(snapshot(2, Some("turn_2"), "stream_2")));
        assert_eq!(app.open["a"].turn.as_deref(), Some("turn_2"));
    }

    #[test]
    fn a_refused_prompt_returns_to_the_composer_ahead_of_what_was_typed_since() {
        let (mut app, commands) =
            asking(serde_json::json!({"id": "i", "kind": "confirm", "title": "Push?"}));
        app.drafts.get_mut("a").unwrap().text = "Ship it".into();
        app.send();
        assert!(
            matches!(commands.try_recv(), Ok(Command::SendPrompt { text, .. }) if text == "Ship it")
        );
        assert_eq!(app.drafts["a"].text, "");
        let refused = || Update::PromptFailed {
            session: "a".into(),
            text: "Ship it".into(),
            error: "409 Conflict".into(),
        };
        app.apply(refused());
        assert_eq!(
            (
                app.drafts["a"].text.as_str(),
                app.drafts["a"].focus,
                app.status.as_str()
            ),
            ("Ship it", 7, "409 Conflict")
        );

        app.drafts.get_mut("a").unwrap().text = "and tag it".into();
        app.apply(refused());
        assert_eq!(app.drafts["a"].text, "Ship it\nand tag it");
    }

    #[test]
    fn the_dock_takes_no_keys_behind_a_file_tab_or_an_overlay() {
        let (mut app, commands) =
            asking(serde_json::json!({"id": "i", "kind": "confirm", "title": "Push?"}));
        app.open_file("a", "README.md");
        assert!(!app.dock_key(&press(Key::Text("y".into()))));
        app.select_file("a", None);
        app.begin_new_session();
        assert!(!app.dock_key(&press(Key::Text("y".into()))));
        while let Ok(command) = commands.try_recv() {
            assert!(!matches!(command, Command::Respond { .. }));
        }
    }

    #[test]
    fn recorded_paths_resolve_inside_the_workspace_only() {
        assert_eq!(
            workspace_path("/w/kit/src/a.rs", "/w/kit").as_deref(),
            Some("src/a.rs")
        );
        assert_eq!(
            workspace_path("./src/a.rs", "/w/kit").as_deref(),
            Some("src/a.rs")
        );
        assert_eq!(workspace_path("/tmp/shot.png", "/w/kit"), None);
        assert_eq!(workspace_path("/w/kit-other/a.rs", "/w/kit"), None);
        assert_eq!(
            home_relative_to("/Users/me/Developer/kit", "/Users/me"),
            "~/Developer/kit"
        );
        assert_eq!(
            home_relative_to("/Users/merlin", "/Users/me"),
            "/Users/merlin"
        );
    }

    #[test]
    fn times_parse_and_read_as_the_launcher_writes_them() {
        let then = parse_time("2026-12-17T16:53:17.912637Z").unwrap();
        assert_eq!(parse_time("1970-01-02T00:00:00Z"), Some(86_400));
        assert_eq!(relative_time(then, then + 12 * 60), "12 min ago");
        assert_eq!(relative_time(then, then + 2 * 3600), "2 hr ago");
        assert_eq!(relative_time(then, then + 30 * 3600), "yesterday");
        assert_eq!(relative_time(then, then + 3 * 86_400), "3 days ago");
        assert_eq!(relative_time(then, then + 8 * 86_400), "last week");
    }
}
