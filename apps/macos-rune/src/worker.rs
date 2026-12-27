//! The background side of the app: one dispatcher thread that owns the API
//! client, a fixed set of request threads, and one event-stream thread per
//! open session. Results come back to the UI over a channel, and the Rune
//! waker asks for the next frame.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, SyncSender, sync_channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use rune::Waker;

use crate::client::{EventCursor, EventPage, KitClient, StreamEnd};
use crate::models::{
    ActivityEntry, CreateSessionInput, FileIndexEntry, InteractionResponse, Model, SessionInfo,
    SessionSnapshot, Settings,
};

pub enum Command {
    Refresh,
    OpenSession(String),
    CloseSession(String),
    SendPrompt {
        session: String,
        text: String,
    },
    Abort {
        session: String,
        turn: String,
    },
    OpenFile {
        session: String,
        path: String,
    },
    CreateSession(CreateSessionInput),
    /// Loads what the New session sheet offers: the models and the defaults.
    LoadCatalog,
    Respond {
        session: String,
        interaction: String,
        response: InteractionResponse,
    },
}

pub enum Update {
    Ready(String),
    ConnectFailed(String),
    Sessions(Vec<SessionInfo>),
    Activity(Vec<ActivityEntry>),
    Models(Vec<Model>),
    Settings(Settings),
    Snapshot(SessionSnapshot),
    FileIndex {
        session: String,
        entries: Vec<FileIndexEntry>,
        error: Option<String>,
    },
    File {
        key: String,
        content: Result<String, String>,
    },
    Created(SessionInfo),
    CreateFailed(String),
    /// The server refused a prompt; `text` goes back to the composer.
    PromptFailed {
        session: String,
        text: String,
        error: String,
    },
    /// The server took an answer.
    Responded {
        interaction: String,
    },
    /// The server refused an answer, so the request still waits.
    RespondFailed {
        interaction: String,
        error: String,
    },
    Error(String),
}

pub fn start(commands: Receiver<Command>, updates: Sender<Update>, wake: Waker) {
    std::thread::Builder::new()
        .name("kit-api".into())
        .spawn(move || dispatch(commands, updates, wake))
        .expect("spawn kit-api thread");
}

/// How many requests run at once, and how many more may wait their turn.
const REQUEST_THREADS: usize = 4;
const REQUEST_QUEUE: usize = 32;
/// The least time between two snapshots that a stream's ordinary events ask for.
const REFRESH_GAP: Duration = Duration::from_millis(120);
const BACKED_UP: &str = "Kit Server requests are backed up; try again";

type Job = Box<dyn FnOnce() + Send + 'static>;

/// What a request needs: the client, the way back to the UI, and the threads requests run on.
#[derive(Clone)]
struct Io {
    client: KitClient,
    updates: Sender<Update>,
    wake: Waker,
    jobs: SyncSender<Job>,
}

impl Io {
    fn send(&self, update: Update) -> bool {
        let delivered = self.updates.send(update).is_ok();
        (self.wake)();
        delivered
    }

    /// Runs `work` on a request thread and sends what it returns. When the
    /// queue is full nothing runs, and `refused` says so with the reason.
    fn request(
        &self,
        refused: impl FnOnce(String) -> Update,
        work: impl FnOnce(&KitClient) -> Vec<Update> + Send + 'static,
    ) {
        let io = self.clone();
        let job: Job = Box::new(move || {
            for update in work(&io.client) {
                io.send(update);
            }
        });
        if self.jobs.try_send(job).is_err() {
            self.send(refused(BACKED_UP.into()));
        }
    }
}

/// Starts the request threads, which end when the dispatcher does.
fn start_requests() -> Result<SyncSender<Job>, String> {
    let (jobs, queue) = sync_channel::<Job>(REQUEST_QUEUE);
    let queue = Arc::new(Mutex::new(queue));
    let mut started = 0;
    let mut failure = String::new();
    for index in 0..REQUEST_THREADS {
        let queue = Arc::clone(&queue);
        let spawned = std::thread::Builder::new()
            .name(format!("kit-request-{index}"))
            .spawn(move || {
                loop {
                    let job = match queue.lock().unwrap_or_else(|e| e.into_inner()).recv() {
                        Ok(job) => job,
                        Err(_) => return,
                    };
                    job();
                }
            });
        match spawned {
            Ok(_) => started += 1,
            Err(error) => failure = error.to_string(),
        }
    }
    if started == 0 {
        Err(format!("start request threads: {failure}"))
    } else {
        Ok(jobs)
    }
}

fn dispatch(commands: Receiver<Command>, updates: Sender<Update>, wake: Waker) {
    let send = |update| {
        let _ = updates.send(update);
        wake();
    };
    let client = match KitClient::local() {
        Ok(client) => client,
        Err(error) => return send(Update::ConnectFailed(error)),
    };
    let jobs = match start_requests() {
        Ok(jobs) => jobs,
        Err(error) => return send(Update::ConnectFailed(error)),
    };
    send(Update::Ready(client.server_label()));
    let io = Io {
        client,
        updates: updates.clone(),
        wake: wake.clone(),
        jobs,
    };
    let mut streams: HashMap<String, Arc<AtomicBool>> = HashMap::new();
    let listing = Arc::new(AtomicBool::new(false));
    watch_activity(&io);
    load_catalog(&io);
    while let Ok(command) = commands.recv() {
        match command {
            Command::Refresh => {
                // One listing answers every refresh asked for while it runs.
                if listing.swap(true, Ordering::AcqRel) {
                    continue;
                }
                let (done, undone) = (Arc::clone(&listing), Arc::clone(&listing));
                io.request(
                    move |error| {
                        undone.store(false, Ordering::Release);
                        Update::Error(error)
                    },
                    move |client| {
                        let result = client.list_sessions();
                        done.store(false, Ordering::Release);
                        vec![result.map_or_else(Update::Error, Update::Sessions)]
                    },
                );
            }
            Command::OpenSession(id) => {
                // The stream thread reads the session's snapshots, the first one included.
                if !streams.contains_key(&id) {
                    let stop = Arc::new(AtomicBool::new(false));
                    let (follower, session, flag) = (io.clone(), id.clone(), Arc::clone(&stop));
                    let spawned = std::thread::Builder::new()
                        .name("kit-events".into())
                        .spawn(move || follow(&follower, &session, &flag));
                    match spawned {
                        Ok(_) => drop(streams.insert(id.clone(), stop)),
                        Err(error) => {
                            drop(io.send(Update::Error(format!("follow session: {error}"))))
                        }
                    }
                }
                let session = id.clone();
                io.request(
                    move |error| Update::FileIndex {
                        session,
                        entries: Vec::new(),
                        error: Some(error),
                    },
                    move |client| {
                        vec![match client.file_index(&id) {
                            Ok(index) => Update::FileIndex {
                                session: index.session_id,
                                entries: index.entries,
                                error: None,
                            },
                            Err(error) => Update::FileIndex {
                                session: id,
                                entries: Vec::new(),
                                error: Some(error),
                            },
                        }]
                    },
                );
            }
            Command::CloseSession(id) => {
                if let Some(stop) = streams.remove(&id) {
                    stop.store(true, Ordering::Relaxed);
                }
            }
            Command::SendPrompt { session, text } => {
                let (refused_session, refused_text) = (session.clone(), text.clone());
                io.request(
                    move |error| Update::PromptFailed {
                        session: refused_session,
                        text: refused_text,
                        error,
                    },
                    move |client| {
                        if let Err(error) = client.prompt(&session, &text) {
                            return vec![Update::PromptFailed {
                                session,
                                text,
                                error,
                            }];
                        }
                        vec![
                            client
                                .snapshot(&session)
                                .map_or_else(Update::Error, Update::Snapshot),
                        ]
                    },
                );
            }
            Command::Abort { session, turn } => {
                io.request(Update::Error, move |client| {
                    if let Err(error) = client.abort(&session, &turn) {
                        return vec![Update::Error(error)];
                    }
                    vec![
                        client
                            .snapshot(&session)
                            .map_or_else(Update::Error, Update::Snapshot),
                    ]
                });
            }
            Command::OpenFile { session, path } => {
                let key = file_key(&session, &path);
                let refused_key = key.clone();
                io.request(
                    move |error| Update::File {
                        key: refused_key,
                        content: Err(error),
                    },
                    move |client| {
                        vec![Update::File {
                            key,
                            content: client.read_file(&session, &path),
                        }]
                    },
                );
            }
            Command::CreateSession(input) => {
                io.request(Update::CreateFailed, move |client| {
                    vec![
                        client
                            .create_session(&input)
                            .map_or_else(Update::CreateFailed, Update::Created),
                    ]
                });
            }
            Command::LoadCatalog => load_catalog(&io),
            Command::Respond {
                session,
                interaction,
                response,
            } => {
                let refused = interaction.clone();
                io.request(
                    move |error| Update::RespondFailed {
                        interaction: refused,
                        error,
                    },
                    move |client| {
                        if let Err(error) = client.respond(&session, &interaction, &response) {
                            return vec![Update::RespondFailed { interaction, error }];
                        }
                        // The snapshot first, so the request leaves the dock before it unlocks.
                        let mut updates: Vec<Update> = client
                            .snapshot(&session)
                            .map(Update::Snapshot)
                            .into_iter()
                            .collect();
                        updates.push(Update::Responded { interaction });
                        updates
                    },
                );
            }
        }
    }
    for stop in streams.values() {
        stop.store(true, Ordering::Relaxed);
    }
}

fn load_catalog(io: &Io) {
    io.request(Update::Error, |client| {
        vec![client.models().map_or_else(Update::Error, Update::Models)]
    });
    io.request(Update::Error, |client| {
        vec![
            client
                .settings()
                .map_or_else(Update::Error, Update::Settings),
        ]
    });
}

/// Polls which sessions are busy, and reports each change. The thread ends
/// when the app stops listening.
fn watch_activity(io: &Io) {
    let watcher = io.clone();
    let spawned = std::thread::Builder::new()
        .name("kit-activity".into())
        .spawn(move || {
            let mut last: Option<Vec<(String, String)>> = None;
            loop {
                if let Ok(entries) = watcher.client.activity() {
                    let mut key: Vec<(String, String)> = entries
                        .iter()
                        .map(|e| (e.session_id.clone(), e.status.clone()))
                        .collect();
                    key.sort();
                    if last.as_ref() != Some(&key) {
                        last = Some(key);
                        if !watcher.send(Update::Activity(entries)) {
                            return;
                        }
                    }
                }
                std::thread::sleep(Duration::from_millis(1500));
            }
        });
    if let Err(error) = spawned {
        io.send(Update::Error(format!("watch activity: {error}")));
    }
}

/// Keeps one open session current until `stop` is set: reads a snapshot, then
/// follows the event stream from the snapshot's cursor and reads a new
/// snapshot for each page of events the last one doesn't include. When the
/// stream ends or asks for a resync, it starts over from a fresh snapshot.
fn follow(io: &Io, session: &str, stop: &AtomicBool) {
    let mut failures = 0u32;
    while !stop.load(Ordering::Relaxed) {
        let snapshot = match io.client.snapshot(session) {
            Ok(snapshot) => snapshot,
            Err(error) => {
                // One report per outage, not one per retry.
                if failures == 0 && !io.send(Update::Error(error)) {
                    return;
                }
                failures += 1;
                pause(stop, failures);
                continue;
            }
        };
        let start = EventCursor {
            stream: snapshot.event_stream_id.clone(),
            after: snapshot.event_cursor,
        };
        if !io.send(Update::Snapshot(snapshot)) {
            return;
        }
        let mut cursor = start.clone();
        let mut refreshed = Instant::now();
        let mut progressed = false;
        let end = io.client.read_events(session, &start, stop, |page| {
            progressed = true;
            if page.last_sequence <= cursor.after {
                return Ok(());
            }
            if !urgent(&page) {
                // Events that arrive meanwhile wait in the socket, and the next snapshot includes them.
                std::thread::sleep(REFRESH_GAP.saturating_sub(refreshed.elapsed()));
            }
            let snapshot = io.client.snapshot(session)?;
            refreshed = Instant::now();
            if snapshot.event_stream_id != cursor.stream {
                return Err("the session's event stream changed".into());
            }
            cursor.after = cursor.after.max(snapshot.event_cursor);
            if io.send(Update::Snapshot(snapshot)) {
                Ok(())
            } else {
                Err("the app stopped listening".into())
            }
        });
        match end {
            StreamEnd::Stopped => return,
            StreamEnd::Resync if progressed => failures = 0,
            StreamEnd::Resync | StreamEnd::Dropped(_) => {
                failures = if progressed { 1 } else { failures + 1 };
                pause(stop, failures);
            }
        }
    }
}

/// Whether a page holds an event the person is waiting to see.
fn urgent(page: &EventPage) -> bool {
    page.kinds.iter().any(|kind| {
        matches!(
            kind.as_str(),
            "turn.started"
                | "turn.completed"
                | "assistant.completed"
                | "interaction.requested"
                | "interaction.resolved"
                | "session.name.changed"
                | "session.configuration.changed"
        )
    })
}

/// Waits before a retry, longer after each failure, and returns early once `stop` is set.
fn pause(stop: &AtomicBool, failures: u32) {
    let until = Instant::now()
        + Duration::from_millis(800)
            .saturating_mul(failures)
            .min(Duration::from_secs(5));
    while !stop.load(Ordering::Relaxed) && Instant::now() < until {
        std::thread::sleep(Duration::from_millis(100));
    }
}

pub fn file_key(session: &str, path: &str) -> String {
    format!("{session}\u{1f}{path}")
}
