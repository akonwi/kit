//! Kit for Mac, rebuilt in Rune: an MVP of the session window.
//!
//! It talks to the local Kit Server over the published session API, and
//! covers the surfaces the port asked for first: the session sidebar, the
//! launcher and New session sheet, session tiles (no browser or terminal
//! tabs), file tabs with a Markdown preview, the transcript, and the
//! interaction dock.
//!
//! Layout, colour and type follow the Kit App Paper file: "5 · Active
//! session · side tabs", "4 · Empty · no open session", "6 · New session ·
//! form" and "Explore · interaction dock". The window frame is Liquid Glass
//! under half the frame colour, as ADR 0064 decides; tiles stay opaque.

mod client;
mod fixtures;
mod icons;
mod models;
mod state;
mod theme;
mod transcript;
mod worker;

use std::borrow::Cow;
use std::sync::mpsc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rune::{
    Align, AppSpec, Chrome, Color, Cx, El, FileDialogOptions, GrowthSpec, Icon, Key, KeyEvent,
    ScrollSpec, Side, SystemMaterial, TextEdit, TextStyle, Tx, auto_grow, col, el, icon, row, text,
    text_input,
};
use rune_kit::Markdown;

use crate::models::{InteractionRequest, SessionInfo};
use crate::state::{
    App, NewSession, OpenSession, SPINNER_FRAMES, SPINNER_INTERVAL, Selection, SheetMenu,
    home_relative, parse_time, preview_key, relative_time, workspace_path,
};
use crate::theme::{Theme, mono, ui, ui_w};
use crate::transcript::{Row, Status, Tone, ToolCall, ToolItem};
use crate::worker::Command;

static JETBRAINS_MONO: &[&[u8]] = &[
    include_bytes!("../../../assets/kit/fonts/JetBrainsMono-Regular.ttf"),
    include_bytes!("../../../assets/kit/fonts/JetBrainsMono-Medium.ttf"),
    include_bytes!("../../../assets/kit/fonts/JetBrainsMono-Bold.ttf"),
];

/// How much of the frame colour covers the window's glass (ADR 0064).
const GLASS_TINT: f32 = 0.5;
/// The transcript's reading column and the composer's, at their widest.
const COLUMN: f32 = 780.0;
const COMPOSER_COLUMN: f32 = 844.0;

thread_local! {
    static COMMANDS: std::cell::RefCell<Option<mpsc::Receiver<Command>>> = const { std::cell::RefCell::new(None) };
    static THEMES: (Theme, Theme) = (Theme::new(false), Theme::new(true));
}

fn init() -> App {
    let (update_tx, update_rx) = mpsc::channel();
    let (command_tx, command_rx) = mpsc::channel();
    let app = App::new(update_rx, update_tx, command_tx);
    // The dispatcher needs the receiving half; hand it over through a
    // thread-local because `init` is a plain fn.
    COMMANDS.with(|slot| *slot.borrow_mut() = Some(command_rx));
    app
}

fn setup(app: &mut App, wake: rune::Waker) {
    let commands = COMMANDS.with(|slot| slot.borrow_mut().take());
    // A snapshot scene shows its own fixture and reaches no server.
    if app.offline {
        return;
    }
    if let Some(commands) = commands {
        worker::start(commands, app.updates_clone(), wake);
    }
    app.refresh();
}

fn poll(app: &mut App, now: f64, tx: &mut Tx) -> bool {
    let changed = app.poll(now);
    if app.spinning() {
        tx.wake_after(Duration::from_secs_f64(SPINNER_INTERVAL));
    }
    changed
}

fn view(app: &App, cx: &mut Cx<App>) -> El {
    let t = THEMES.with(|(light, dark)| {
        if cx.system_dark() {
            dark.clone()
        } else {
            light.clone()
        }
    });
    // The frame is glass under the frame colour; Reduce Transparency draws it opaque.
    // On macOS the glass view replaces its own element's fill, so the colour is a layer above it.
    let (frame, tint) = if cx.system_reduced_transparency() {
        (el(), t.frame)
    } else {
        (
            el().system_material(SystemMaterial::Glass),
            t.frame.alpha(GLASS_TINT),
        )
    };
    let tiles = row()
        .w_full()
        .h_full()
        .fill(tint)
        .child(sidebar(app, &t))
        .child(workspace(app, &t));
    let mut root = frame.w_full().h_full().child(tiles);
    if app.palette.is_some() {
        root = root.child(palette(app, &t));
    }
    if let Some(sheet) = &app.sheet {
        root = root.child(new_session_sheet(app, sheet, &t));
        if let Some(menu) = sheet_menu(app, sheet, &t) {
            root = root.child(menu);
        }
    }
    root
}

// ---------------------------------------------------------------------------
// Small parts

fn glyph(source: &'static Icon, size: f32, color: Color) -> El {
    icon(source, size).color(color)
}

/// Kit's Braille spinner: the frame's dots in a 12 × 14 cell.
fn spinner(app: &App, color: Color) -> El {
    dots(SPINNER_FRAMES[app.spinner % SPINNER_FRAMES.len()], color)
}

fn dots(frame: u8, color: Color) -> El {
    const POSITIONS: [(f32, f32); 8] = [
        (0.0, 0.0),
        (0.0, 1.0),
        (0.0, 2.0),
        (1.0, 0.0),
        (1.0, 1.0),
        (1.0, 2.0),
        (0.0, 3.0),
        (1.0, 3.0),
    ];
    let mut cell = el().size(12.0, 14.0);
    for (bit, (x, y)) in POSITIONS.iter().enumerate() {
        if frame & (1 << bit) != 0 {
            cell = cell.child(
                el().absolute(x * 5.0 + 2.0, y * 3.5 + 1.0)
                    .size(2.5, 2.5)
                    .radius(1.25)
                    .fill(color),
            );
        }
    }
    cell
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Marker {
    Running,
    Waiting,
    Finished,
}

fn marker_of(app: &App, id: &str) -> Option<Marker> {
    if app.waiting(id) {
        Some(Marker::Waiting)
    } else if app.running(id) {
        Some(Marker::Running)
    } else if app.finished.contains(id) {
        Some(Marker::Finished)
    } else {
        None
    }
}

fn marker(app: &App, marker: Option<Marker>, t: &Theme) -> El {
    let slot = row().w(14.0).justify_center().items_center();
    match marker {
        Some(Marker::Running) => slot.child(spinner(app, t.accent)),
        Some(Marker::Waiting) => slot.child(glyph(&icons::QUESTION_MARK, 12.0, t.warning)),
        Some(Marker::Finished) => slot.child(glyph(&icons::CHECK, 12.0, t.success)),
        None => slot,
    }
}

fn field(t: &Theme) -> El {
    row()
        .w_full()
        .h(30.0)
        .px(10.0)
        .gap(8.0)
        .items_center()
        .radius(3.0)
        .fill(t.raised)
        .border(1.0, t.border)
        .border_layout()
}

fn input(edit: &TextEdit, style: TextStyle, t: &Theme) -> El {
    text_input(edit, style)
        .single_line()
        .color(t.text)
        .caret(t.text, t.accent.alpha(0.35))
        .grow(1.0)
        .min_w(0.0)
}

// ---------------------------------------------------------------------------
// Sidebar

fn sidebar(app: &App, t: &Theme) -> El {
    let plus = row()
        .key("new-session")
        .size(26.0, 26.0)
        .radius(3.0)
        .center()
        .hover_fill(t.frame_hover)
        .label("New session")
        .on_press(|s: &mut App, _: &mut Tx| s.show_launcher())
        .child(glyph(&icons::PLUS, 14.0, t.muted));
    let title_row = row()
        .w_full()
        .h(44.0)
        .px(8.0)
        .items_center()
        .justify_end()
        .window_drag()
        .child(plus);

    // Families sit 8 pt apart; sessions with nothing beneath them share a
    // group, 2 pt apart, as rows of one list.
    let mut tree = col().w_full().gap(8.0).pt(8.0);
    let mut lone: Option<El> = None;
    for root in app.roots() {
        if app.children(root).is_empty() {
            lone = Some(
                lone.unwrap_or_else(|| col().w_full().gap(2.0))
                    .child(family(app, root, t)),
            );
        } else {
            if let Some(group) = lone.take() {
                tree = tree.child(group);
            }
            tree = tree.child(family(app, root, t));
        }
    }
    if app.launcher {
        lone = Some(
            lone.unwrap_or_else(|| col().w_full().gap(2.0)).child(
                sidebar_row(
                    app,
                    None,
                    "New session",
                    app.selection == Selection::Launcher,
                    None,
                    t,
                )
                .key("launcher-tab")
                .on_press(|s: &mut App, _: &mut Tx| s.show_launcher()),
            ),
        );
    }
    if let Some(group) = lone {
        tree = tree.child(group);
    }
    let footer = row()
        .w_full()
        .h(32.0)
        .pl(8.0)
        .pr(4.0)
        .items_center()
        .child(if app.connected {
            el()
        } else {
            text(app.status.clone())
                .font(ui(11.0, 14.0))
                .color(t.muted)
                .grow(1.0)
                .truncate()
        });
    col()
        .w(248.0)
        .h_full()
        .min_h(0.0)
        .px(8.0)
        .pb(10.0)
        .child(title_row)
        .child(
            col()
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .scroll(ScrollSpec::default())
                .child(tree),
        )
        .child(footer)
}

/// A root session's row, with the open sessions it started beneath it.
fn family(app: &App, id: &str, t: &Theme) -> El {
    let children = app.children(id);
    let collapsed = app.collapsed.contains(id);
    let selected = app.selection == Selection::Session(id.to_owned());
    let trailing = if children.is_empty() {
        None
    } else if collapsed {
        // A closed family shows its most urgent child and how many it hides.
        let hidden = [Marker::Waiting, Marker::Running, Marker::Finished]
            .into_iter()
            .find(|m| children.iter().any(|c| marker_of(app, c) == Some(*m)));
        let mut trail = row().gap(6.0).items_center();
        if hidden.is_some() {
            trail = trail.child(marker(app, hidden, t));
        }
        Some(
            trail
                .child(
                    text(children.len().to_string())
                        .font(mono(11.0, 14.0))
                        .color(t.muted),
                )
                .child(glyph(&icons::CARET_RIGHT, 10.0, t.muted)),
        )
    } else {
        Some(
            row()
                .items_center()
                .child(glyph(&icons::CARET_DOWN, 10.0, t.muted)),
        )
    };
    let trailing = trailing.map(|trail| {
        let toggle = id.to_owned();
        trail
            .h(32.0)
            .on_press(move |s: &mut App, _: &mut Tx| s.toggle_family(&toggle))
    });
    let mut family = col()
        .key(format!("family:{id}"))
        .w_full()
        .gap(2.0)
        .child(session_row(app, id, selected, trailing, t));
    if !children.is_empty() && !collapsed {
        let mut rail = col()
            .grow(1.0)
            .min_w(0.0)
            .gap(2.0)
            .border_sides([0.0, 0.0, 0.0, 1.0], t.border)
            .border_layout();
        for child in children {
            let selected = app.selection == Selection::Session(child.to_owned());
            rail = rail.child(session_row(app, child, selected, None, t));
        }
        family = family.child(row().w_full().pl(31.0).child(rail));
    }
    family
}

fn session_row(app: &App, id: &str, selected: bool, trailing: Option<El>, t: &Theme) -> El {
    let open = id.to_owned();
    sidebar_row(
        app,
        marker_of(app, id),
        &app.title(id),
        selected,
        trailing,
        t,
    )
    .key(format!("tab:{id}"))
    .on_press(move |s: &mut App, _: &mut Tx| s.open_session(&open))
}

fn sidebar_row(
    app: &App,
    mark: Option<Marker>,
    title: &str,
    selected: bool,
    trailing: Option<El>,
    t: &Theme,
) -> El {
    let strong = selected || mark.is_some();
    let mut line = row()
        .w_full()
        .h(32.0)
        .px(8.0)
        .gap(10.0)
        .radius(3.0)
        .items_center()
        .child(marker(app, mark, t))
        .child(
            text(title.to_owned())
                .font(if selected {
                    ui_w(13.0, 500.0, 16.0)
                } else {
                    ui(13.0, 16.0)
                })
                .color(if strong { t.text } else { t.muted })
                .grow(1.0)
                .min_w(0.0)
                .truncate(),
        );
    line = if selected {
        line.fill(t.frame_hover)
    } else {
        line.hover_fill(t.frame_hover.alpha(0.6))
    };
    match trailing {
        Some(trailing) => line.child(trailing),
        None => line,
    }
}

// ---------------------------------------------------------------------------
// Workspace

fn workspace(app: &App, t: &Theme) -> El {
    let tile = match &app.selection {
        Selection::Launcher => launcher(app, t),
        Selection::Session(id) => session_tile(app, id, t),
    };
    col()
        .grow(1.0)
        .h_full()
        .min_w(0.0)
        .min_h(0.0)
        .pb(6.0)
        .pr(6.0)
        .child(session_bar(app, t))
        .child(tile)
}

fn session_bar(app: &App, t: &Theme) -> El {
    let bar = row()
        .w_full()
        .h(44.0)
        .pl(8.0)
        .pr(14.0)
        .gap(14.0)
        .items_center()
        .window_drag();
    let Some(id) = app.selected_session() else {
        return bar;
    };
    let cwd = app
        .session_info(id)
        .map(|s| home_relative(&s.cwd))
        .unwrap_or_default();
    let mut bar = bar.child(
        text(app.title(id))
            .font(ui_w(13.0, 600.0, 16.0))
            .color(t.text)
            .truncate(),
    );
    if !cwd.is_empty() {
        bar = bar.child(
            row()
                .gap(5.0)
                .items_center()
                .min_w(0.0)
                .shrink()
                .child(glyph(&icons::FOLDER_SIMPLE, 12.0, t.muted))
                .child(
                    text(cwd)
                        .font(mono(11.0, 14.0))
                        .color(t.muted)
                        .truncate_head(),
                ),
        );
    }
    bar
}

fn tile(t: &Theme) -> El {
    col()
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .fill(t.surface)
        .radius(4.0)
        .border(1.0, t.border)
        .border_layout()
        .clip_rounded(4.0)
}

fn session_tile(app: &App, id: &str, t: &Theme) -> El {
    let Some(open) = app.open.get(id) else {
        return tile(t);
    };
    let body = match open.active_file.and_then(|i| open.files.get(i)) {
        Some(file) => file_pane(app, id, &file.path, t),
        None => conversation(app, id, open, t),
    };
    tile(t)
        .key(format!("tile:{id}"))
        .child(tab_strip(id, open, t))
        .child(body)
}

fn tab_strip(id: &str, open: &OpenSession, t: &Theme) -> El {
    let agent_selected = open.active_file.is_none();
    let session = id.to_owned();
    let mut strip = row()
        .w_full()
        .h(34.0)
        .child(
            el().w(6.0)
                .h_full()
                .border_sides([0.0, 0.0, 1.0, 0.0], t.border)
                .border_layout(),
        )
        .child(
            tab(agent_selected, t.accent, t)
                .key("tab-agent")
                .on_press(move |s: &mut App, _: &mut Tx| s.select_file(&session, None))
                .child(glyph(
                    &icons::CHAT_CIRCLE,
                    14.0,
                    if agent_selected { t.accent } else { t.muted },
                ))
                .child(tab_label("Agent", agent_selected, t)),
        );
    for (index, file) in open.files.iter().enumerate() {
        let selected = open.active_file == Some(index);
        let (select, close) = (id.to_owned(), id.to_owned());
        strip = strip.child(
            tab(selected, t.strong_border, t)
                .key(format!("tab-file:{}", file.path))
                .on_press(move |s: &mut App, _: &mut Tx| s.select_file(&select, Some(index)))
                .child(glyph(&icons::FILE, 14.0, t.muted))
                .child(tab_label(&file.title, selected, t))
                .child(
                    row()
                        .size(16.0, 16.0)
                        .radius(3.0)
                        .center()
                        .hover_fill(t.hover)
                        .label("Close tab")
                        .on_press(move |s: &mut App, _: &mut Tx| s.close_file(&close, index))
                        .child(glyph(&icons::X, 10.0, t.muted)),
                ),
        );
    }
    let add = row()
        .key("tab-add")
        .size(22.0, 22.0)
        .radius(3.0)
        .center()
        .hover_fill(t.hover)
        .label("Open file")
        .on_press(|s: &mut App, _: &mut Tx| s.show_palette())
        .child(glyph(&icons::PLUS, 12.0, t.muted));
    strip.child(
        row()
            .grow(1.0)
            .h_full()
            .px(6.0)
            .items_center()
            .border_sides([0.0, 0.0, 1.0, 0.0], t.border)
            .border_layout()
            .child(add),
    )
}

/// A tile tab: the selected one is underlined in `mark`, over the strip's rule.
fn tab(selected: bool, mark: Color, t: &Theme) -> El {
    row()
        .h_full()
        .px(10.0)
        .gap(8.0)
        .items_center()
        .border_sides(
            [0.0, 0.0, if selected { 2.0 } else { 1.0 }, 0.0],
            if selected { mark } else { t.border },
        )
        .border_layout()
}

fn tab_label(label: &str, selected: bool, t: &Theme) -> El {
    text(label.to_owned())
        .font(if selected {
            ui_w(12.0, 600.0, 16.0)
        } else {
            ui(12.0, 16.0)
        })
        .color(if selected { t.text } else { t.muted })
        .truncate()
}

// ---------------------------------------------------------------------------
// Conversation

fn conversation(app: &App, id: &str, open: &OpenSession, t: &Theme) -> El {
    let count = open.rows.len();
    let body = if !open.loaded {
        row()
            .w_full()
            .py(40.0)
            .justify_center()
            .child(spinner(app, t.muted))
    } else if count == 0 {
        col().w_full()
    } else {
        let theme = t.clone();
        let (key_id, build_id, height_id) = (id.to_owned(), id.to_owned(), id.to_owned());
        col()
            .w_full()
            .growth(GrowthSpec::default())
            .virtual_rows(
                count,
                120.0,
                move |s: &App, i| {
                    let row = s
                        .open
                        .get(&key_id)
                        .and_then(|o| o.rows.get(i))
                        .map(Row::id)
                        .unwrap_or("");
                    Cow::Owned(format!("r:{row}"))
                },
                move |s: &App, i| match s.open.get(&build_id) {
                    Some(open) => match open.rows.get(i) {
                        Some(row) => transcript_row(s, &build_id, open, row, &theme),
                        None => col(),
                    },
                    None => col(),
                },
            )
            .virtual_row_heights(move |s: &App, i| {
                s.open
                    .get(&height_id)
                    .and_then(|o| o.heights.get(i))
                    .copied()
            })
    };
    let transcript = col()
        .key("transcript")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .scroll(ScrollSpec::stick_bottom())
        .child(
            col()
                .w_full()
                .items_center()
                .px(32.0)
                .pt(22.0)
                .pb(2.0)
                .child(col().w_full().max_w(COLUMN).child(body)),
        );
    let bottom = match open.pending.first() {
        Some(interaction) => interaction_dock(app, id, interaction, open.pending.len(), t),
        None => composer(app, id, open, t),
    };
    col().w_full().grow(1.0).min_h(0.0).child(transcript).child(
        col()
            .w_full()
            .items_center()
            .px(14.0)
            .pb(14.0)
            .child(col().w_full().max_w(COMPOSER_COLUMN).child(bottom)),
    )
}

fn transcript_row(app: &App, session: &str, open: &OpenSession, row_data: &Row, t: &Theme) -> El {
    let content = match row_data {
        Row::User { text: body, .. } => col()
            .w_full()
            .radius(4.0)
            .fill(t.user)
            .px(20.0)
            .py(18.0)
            .child(
                Markdown::new(body.clone())
                    .style(t.md.clone())
                    .build(&t.kit),
            ),
        Row::Prose { text: body, .. } => col().w_full().child(
            Markdown::new(body.clone())
                .style(t.md.clone())
                .build(&t.kit),
        ),
        Row::Tools { id, items } => {
            tool_batch(app, session, open, id, items, open.batch_open(row_data), t)
        }
        Row::Context { title, summary, .. } => row()
            .w_full()
            .h(28.0)
            .px(8.0)
            .gap(10.0)
            .items_center()
            .child(row().w(16.0).justify_center().child(glyph(
                &icons::ARROWS_LEFT_RIGHT,
                14.0,
                t.muted,
            )))
            .child(text((*title).to_owned()).font(ui(13.0, 16.0)).color(t.text))
            .child(
                text(summary.clone())
                    .font(ui(12.0, 16.0))
                    .color(t.muted)
                    .grow(1.0)
                    .min_w(0.0)
                    .truncate(),
            ),
        Row::Error { text: body, .. } => row()
            .w_full()
            .gap(10.0)
            .px(8.0)
            .child(row().w(16.0).pt(2.0).justify_center().child(glyph(
                &icons::WARNING_CIRCLE,
                14.0,
                t.danger,
            )))
            .child(
                text(body.clone())
                    .font(ui(13.0, 18.0))
                    .color(t.danger)
                    .grow(1.0)
                    .min_w(0.0)
                    .wrap(),
            ),
    };
    col().w_full().pb(20.0).child(content)
}

fn tool_batch(
    app: &App,
    session: &str,
    open: &OpenSession,
    id: &str,
    items: &[ToolItem],
    shown: bool,
    t: &Theme,
) -> El {
    let count = transcript::call_count(items);
    let mut batch = col().w_full().gap(2.0);
    if count > 1 {
        let failures = transcript::failure_count(items);
        let live = items
            .iter()
            .any(|i| matches!(i, ToolItem::Call(c) if c.status == Status::Running));
        let lead = if live && !shown {
            spinner(app, t.accent)
        } else {
            glyph(
                if shown {
                    &icons::CARET_DOWN
                } else {
                    &icons::CARET_RIGHT
                },
                10.0,
                t.muted,
            )
        };
        let mut header = row()
            .key(format!("batch:{id}"))
            .h(24.0)
            .px(8.0)
            .gap(10.0)
            .radius(4.0)
            .items_center()
            .w_fit()
            .hover_fill(t.hover)
            .child(row().w(16.0).justify_center().child(lead))
            .child(
                text(format!("{count} tool calls"))
                    .font(ui(12.0, 16.0))
                    .color(t.muted),
            );
        if failures > 0 {
            header = header
                .child(text("·").font(ui(12.0, 16.0)).color(t.muted))
                .child(
                    text(format!("{failures} failed"))
                        .font(ui(12.0, 16.0))
                        .color(t.danger),
                );
        }
        let (sid, bid) = (session.to_owned(), id.to_owned());
        batch = batch.child(header.on_press(move |s: &mut App, _: &mut Tx| {
            if let Some(open) = s.open.get_mut(&sid) {
                open.toggle_batch(&bid);
            }
        }));
    }
    if !shown {
        return batch;
    }
    // Rows share one title column, as wide as the widest title needs.
    let title_width = items
        .iter()
        .filter_map(|i| match i {
            ToolItem::Call(call) => Some(call.title.chars().count() as f32 * 6.6),
            ToolItem::Thinking(_) => None,
        })
        .fold(112.0_f32, f32::max)
        .min(180.0)
        .ceil();
    let cwd = app
        .session_info(session)
        .map(|s| s.cwd.as_str())
        .unwrap_or("");
    for item in items {
        batch = batch.child(match item {
            ToolItem::Thinking(body) => col().w_full().pl(34.0).py(4.0).child(
                Markdown::new(body.clone())
                    .style(t.md.clone())
                    .build(&t.kit),
            ),
            ToolItem::Call(call) => {
                let detail = open.open_call.as_deref() == Some(call.id.as_str());
                tool_row(app, session, call, title_width, cwd, detail, t)
            }
        });
    }
    batch
}

fn tool_row(
    app: &App,
    session: &str,
    call: &ToolCall,
    title_width: f32,
    cwd: &str,
    detail: bool,
    t: &Theme,
) -> El {
    let not_run = call.status == Status::NotRun;
    let lead = match call.status {
        Status::Running => spinner(app, t.accent),
        Status::Failed => glyph(call.icon, 14.0, t.danger),
        _ => glyph(call.icon, 14.0, t.muted),
    };
    let mut line = row()
        .w_full()
        .h(28.0)
        .px(8.0)
        .gap(10.0)
        .items_center()
        .child(row().w(16.0).justify_center().child(lead))
        .child(
            text(call.title.clone())
                .font(ui(13.0, 16.0))
                .color(if not_run { t.muted } else { t.text })
                .w(title_width)
                .truncate(),
        );
    let mut details = row().grow(1.0).min_w(0.0).items_center();
    if let Some(chip) = &call.chip {
        let label =
            text(chip.clone())
                .font(mono(11.0, 16.0))
                .color(if not_run { t.muted } else { t.text });
        let label = if call.chip_is_path {
            label.truncate_head()
        } else {
            label.truncate()
        };
        let mut pill = row()
            .min_w(0.0)
            .shrink()
            .px(6.0)
            .py(2.0)
            .radius(3.0)
            .items_center()
            .fill(t.chip)
            .child(label.min_w(0.0).shrink());
        // A chip that names a workspace file opens it in a tab.
        if let Some(path) = call
            .file
            .as_deref()
            .and_then(|f| workspace_path(f, cwd))
            .filter(|_| !not_run)
        {
            let sid = session.to_owned();
            pill = pill
                .hover_fill(t.frame_hover)
                .label(format!("Open {chip}"))
                .on_press(move |s: &mut App, _: &mut Tx| s.open_file(&sid, &path));
        }
        details = details.child(pill);
    }
    line = line.child(details);
    for fact in &call.facts {
        let color = match fact.tone {
            Tone::Muted => t.muted,
            Tone::Text => t.text,
            Tone::Success => t.success,
            Tone::Danger => t.danger,
        };
        line = line.child(text(fact.text.clone()).font(mono(11.0, 14.0)).color(color));
    }
    let expandable = !not_run && !call.output.trim().is_empty();
    line = line.child(if expandable {
        glyph(
            if detail {
                &icons::CARET_DOWN
            } else {
                &icons::CARET_RIGHT
            },
            10.0,
            if detail { t.text } else { t.muted },
        )
    } else {
        el().size(10.0, 10.0)
    });
    let mut block = col().key(format!("call:{}", call.id)).w_full().radius(4.0);
    if expandable {
        let (sid, cid) = (session.to_owned(), call.id.clone());
        line = line.on_press(move |s: &mut App, _: &mut Tx| {
            if let Some(open) = s.open.get_mut(&sid) {
                open.toggle_call(&cid);
            }
        });
    }
    if detail && expandable {
        let output: String = call.output.lines().take(40).collect::<Vec<_>>().join("\n");
        block = block
            .fill(t.raised)
            .border(1.0, t.border)
            .border_layout()
            .clip_rounded(4.0)
            .child(line)
            .child(el().w_full().h(1.0).fill(t.border))
            .child(
                col().w_full().px(12.0).py(10.0).child(
                    text(output)
                        .font(mono(12.0, 18.0))
                        .color(t.text)
                        .wrap()
                        .selectable(true),
                ),
            );
    } else {
        block = block.child(if expandable {
            line.radius(4.0).hover_fill(t.hover)
        } else {
            line
        });
    }
    block
}

fn model_label(app: &App, id: &str) -> String {
    app.models
        .iter()
        .find(|m| m.id == id)
        .map(|m| m.name.clone())
        .unwrap_or_else(|| {
            id.split_once('/')
                .map(|(_, name)| name)
                .unwrap_or(id)
                .to_owned()
        })
}

fn composer(app: &App, id: &str, open: &OpenSession, t: &Theme) -> El {
    let fallback = TextEdit::new("");
    let draft = app.drafts.get(id).unwrap_or(&fallback);
    let edit_id = id.to_owned();
    let editor = auto_grow(
        text_input(draft, ui(14.0, 20.0))
            .color(t.text)
            .caret(t.text, t.accent.alpha(0.35))
            .label("Message")
            .placeholder(
                if open.turn.is_some() {
                    "Queue a message…"
                } else {
                    "Ask Kit…"
                },
                t.muted,
            )
            .on_edit(move |s: &mut App| {
                s.drafts
                    .entry(edit_id.clone())
                    .or_insert_with(|| TextEdit::new(""))
            })
            .on_submit(|s: &mut App, _: &mut Tx| s.send()),
        1,
        8,
    )
    .key("composer")
    .w_full();

    let mut chip = row()
        .h(24.0)
        .radius(3.0)
        .border(1.0, t.border)
        .border_layout()
        .items_center()
        .clip_rounded(3.0);
    if let Some(info) = &open.info {
        chip = chip.child(
            text(model_label(app, &info.model))
                .font(ui(12.0, 16.0))
                .color(t.muted)
                .px(8.0),
        );
        if !info.thinking_level.is_empty() {
            chip = chip.child(el().w(1.0).h_full().fill(t.border)).child(
                text(info.thinking_level.clone())
                    .font(ui(12.0, 16.0))
                    .color(t.muted)
                    .px(8.0),
            );
        }
    }
    // While a turn runs the button stops it; Return still queues what is typed.
    let stops = open.turn.is_some();
    let send = row()
        .key("send")
        .size(26.0, 26.0)
        .radius(3.0)
        .center()
        .fill(t.text);
    let send = if stops {
        send.label("Stop")
            .on_press(|s: &mut App, _: &mut Tx| s.stop())
            .child(glyph(&icons::STOP, 12.0, t.surface))
    } else {
        send.label("Send")
            .on_press(|s: &mut App, _: &mut Tx| s.send())
            .child(glyph(&icons::ARROW_UP, 12.0, t.surface))
    };
    let box_ = col()
        .w_full()
        .gap(10.0)
        .px(12.0)
        .py(10.0)
        .radius(4.0)
        .fill(t.raised)
        .border(1.0, t.border)
        .border_layout()
        .child(editor)
        .child(
            row()
                .w_full()
                .items_center()
                .justify_between()
                .child(chip)
                .child(send),
        );
    let mut area = col().w_full();
    if app.running(id) {
        // The activity line: what the turn is doing, above the composer.
        area = area.child(
            col().w_full().pb(10.0).child(
                row()
                    .w_full()
                    .h(30.0)
                    .pl(13.0)
                    .pr(10.0)
                    .gap(8.0)
                    .items_center()
                    .radius(4.0)
                    .fill(t.frame)
                    .border(1.0, t.border)
                    .border_layout()
                    .child(spinner(app, t.accent))
                    .child(
                        text("Working…")
                            .font(ui(13.0, 18.0))
                            .color(t.muted)
                            .grow(1.0)
                            .truncate(),
                    ),
            ),
        );
    }
    area.child(box_)
}

// ---------------------------------------------------------------------------
// Interaction dock

/// A dock button. While an answer is `sending` the buttons lock: the primary
/// one spins and the others dim, and none takes a press.
fn dock_button(
    app: &App,
    label: &str,
    key: Option<&str>,
    primary: bool,
    sending: bool,
    t: &Theme,
) -> El {
    let mut button = row().h(24.0).px(10.0).gap(4.0).radius(3.0).items_center();
    button = if primary {
        button.fill(t.text)
    } else {
        button.border(1.0, t.border).border_layout()
    };
    if !primary && !sending {
        button = button.hover_fill(t.hover);
    }
    if primary && sending {
        button = button.child(spinner(app, t.surface));
    }
    let ink = match (primary, sending) {
        (true, _) => t.surface,
        (false, false) => t.text,
        (false, true) => t.strong_border,
    };
    button = button.child(text(label.to_owned()).font(ui(12.0, 16.0)).color(ink));
    if let Some(key) = key {
        let hint = match (primary, sending) {
            (true, _) => t.surface.alpha(0.55),
            (false, false) => t.muted,
            (false, true) => t.strong_border,
        };
        button = button.child(
            text(key.to_owned())
                .font(mono(11.0, 14.0))
                .color(hint)
                .pl(4.0),
        );
    }
    button
}

/// The row at an edge of a long option list that counts the options past it.
fn more_row(count: usize, up: bool, t: &Theme) -> El {
    row()
        .w_full()
        .h(24.0)
        .pl(34.0)
        .gap(8.0)
        .radius(3.0)
        .items_center()
        .hover_fill(t.hover)
        .child(glyph(
            if up {
                &icons::CARET_UP
            } else {
                &icons::CARET_DOWN
            },
            10.0,
            t.muted,
        ))
        .child(
            text(format!("{count} more"))
                .font(ui(11.0, 14.0))
                .color(t.muted),
        )
}

fn interaction_dock(
    app: &App,
    session: &str,
    interaction: &InteractionRequest,
    pending: usize,
    t: &Theme,
) -> El {
    let (sid, iid) = (session.to_owned(), interaction.id.clone());
    let mut header = row()
        .w_full()
        .h(36.0)
        .pl(12.0)
        .pr(6.0)
        .gap(10.0)
        .items_center()
        .border_sides([0.0, 0.0, 1.0, 0.0], t.border)
        .border_layout()
        .child(glyph(&icons::QUESTION, 14.0, t.warning))
        .child(
            text(interaction.title.clone())
                .font(ui_w(13.0, 600.0, 16.0))
                .color(t.text)
                .grow(1.0)
                .min_w(0.0)
                .truncate(),
        );
    let sending = app.sending.contains_key(&interaction.id);
    if let Some(plugin) = interaction
        .plugin
        .as_ref()
        .filter(|p| !p.plugin_id.is_empty())
    {
        header = header.child(
            text(plugin.plugin_id.clone())
                .font(mono(11.0, 14.0))
                .color(t.muted),
        );
    }
    if pending > 1 {
        header = header.child(
            text(format!("1 of {pending}"))
                .font(ui(11.0, 14.0))
                .color(t.muted),
        );
    }
    header = header.child(
        row()
            .size(24.0, 24.0)
            .radius(3.0)
            .center()
            .hover_fill(t.frame_hover)
            .label("Cancel")
            .on_press({
                let (sid, iid) = (sid.clone(), iid.clone());
                move |s: &mut App, _: &mut Tx| s.reply_cancel(&sid, &iid)
            })
            .child(glyph(&icons::X, 11.0, t.muted)),
    );

    // The body's 12 pt inset is each child's own, so option rows can reach 6 pt from the edge.
    let mut body = col().w_full().gap(10.0).py(12.0);
    if let Some(detail) = interaction
        .detail
        .as_deref()
        .filter(|d| !d.trim().is_empty())
    {
        // The detail is Markdown, so a code block in it keeps its formatting.
        let style =
            t.md.clone()
                .text(t.muted)
                .body_font(ui(12.0, 18.0))
                .paragraph_margin(0.0, 10.0)
                .code_block(t.surface, t.border)
                .code_block_padding(10.0, 8.0)
                .code_block_text(t.text)
                .code_margin(0.0, 10.0);
        body = body.child(
            col()
                .w_full()
                .px(12.0)
                .child(Markdown::new(detail.to_owned()).style(style).build(&t.kit)),
        );
    }
    let mut footer = row()
        .w_full()
        .h(40.0)
        .pl(12.0)
        .pr(8.0)
        .gap(6.0)
        .items_center()
        .justify_end()
        .border_sides([1.0, 0.0, 0.0, 0.0], t.border)
        .border_layout();
    let mut has_footer = true;
    match interaction.kind.as_str() {
        "confirm" => {
            let (no, yes) = ((sid.clone(), iid.clone()), (sid.clone(), iid.clone()));
            // The primary button is the answer Enter gives.
            let choice = app.confirm_choice(interaction);
            let decline = interaction
                .cancel_label
                .clone()
                .filter(|l| !l.is_empty())
                .unwrap_or_else(|| "No".into());
            let accept = interaction
                .confirm_label
                .clone()
                .filter(|l| !l.is_empty())
                .unwrap_or_else(|| "Yes".into());
            footer = footer
                .child(
                    dock_button(app, &decline, Some("n"), !choice, sending, t)
                        .key("dock-no")
                        .on_press(move |s: &mut App, _: &mut Tx| {
                            s.reply_confirm(&no.0, &no.1, false)
                        }),
                )
                .child(
                    dock_button(app, &accept, Some("y"), choice, sending, t)
                        .key("dock-yes")
                        .on_press(move |s: &mut App, _: &mut Tx| {
                            s.reply_confirm(&yes.0, &yes.1, true)
                        }),
                );
        }
        "select" => {
            has_footer = false;
            let highlighted = app
                .select_highlight
                .get(&interaction.id)
                .copied()
                .unwrap_or(0);
            let window = app.select_window(interaction);
            // Labels share a column as wide as the longest of them, so the details line up.
            // Nothing measures text here, so the width is an estimate from the letter count.
            let longest = interaction
                .options
                .iter()
                .map(|o| o.label.chars().count())
                .max()
                .unwrap_or(0);
            let label_width = (longest as f32 * 7.5 + 22.0).clamp(96.0, 240.0);
            let mut options = col().w_full().px(6.0).gap(2.0);
            if window.start > 0 {
                let (request, to) = (interaction.clone(), window.start.saturating_sub(1));
                options = options.child(
                    more_row(window.start, true, t)
                        .on_press(move |s: &mut App, _: &mut Tx| s.highlight_option(&request, to)),
                );
            }
            for (index, option) in interaction
                .options
                .iter()
                .enumerate()
                .take(window.end)
                .skip(window.start)
            {
                let (osid, oiid, oid) = (sid.clone(), iid.clone(), option.id.clone());
                let hover_id = interaction.id.clone();
                let lit = index == highlighted;
                // A letter answers a row, and there are 26; later rows take the arrows and Enter.
                let letter = if index < 26 {
                    char::from(b'A' + index as u8).to_string()
                } else {
                    String::new()
                };
                let mut line = row()
                    .key(format!("option:{}", option.id))
                    .w_full()
                    .h(30.0)
                    .pl(12.0)
                    .pr(10.0)
                    .gap(10.0)
                    .radius(3.0)
                    .items_center()
                    .on_hover(move |s: &mut App| {
                        s.select_highlight.insert(hover_id.clone(), index);
                    })
                    .on_press(move |s: &mut App, _: &mut Tx| s.reply_option(&osid, &oiid, &oid))
                    .child(text(letter).font(mono(11.0, 14.0)).color(t.muted).w(12.0))
                    .child(
                        text(option.label.clone())
                            .font(if lit {
                                ui_w(13.0, 500.0, 16.0)
                            } else {
                                ui(13.0, 16.0)
                            })
                            .color(t.text)
                            .w(label_width)
                            .truncate(),
                    )
                    .child(
                        text(option.detail.clone().unwrap_or_default())
                            .font(ui(12.0, 16.0))
                            .color(t.muted)
                            .grow(1.0)
                            .min_w(0.0)
                            .truncate(),
                    );
                if lit {
                    line = line.fill(t.accent.alpha(0.18));
                }
                options = options.child(line);
            }
            let below = interaction.options.len() - window.end;
            if below > 0 {
                let (request, to) = (interaction.clone(), window.end);
                options = options.child(
                    more_row(below, false, t)
                        .on_press(move |s: &mut App, _: &mut Tx| s.highlight_option(&request, to)),
                );
            }
            body = body.child(options);
        }
        "input" => {
            let fallback = TextEdit::new("");
            let edit = app
                .interaction_input
                .get(&interaction.id)
                .unwrap_or(&fallback);
            let (edit_id, submit) = (interaction.id.clone(), (sid.clone(), iid.clone()));
            let press = submit.clone();
            body = body.child(
                col().w_full().px(12.0).child(
                    row()
                        .w_full()
                        .h(32.0)
                        .px(10.0)
                        .items_center()
                        .radius(3.0)
                        .fill(t.surface)
                        .border(1.0, t.accent.alpha(0.6))
                        .border_layout()
                        .child(
                            input(edit, ui(13.0, 18.0), t)
                                .key("dock-input")
                                .label(interaction.title.clone())
                                .placeholder(
                                    interaction.placeholder.clone().unwrap_or_default(),
                                    t.strong_border,
                                )
                                .on_edit(move |s: &mut App| {
                                    s.interaction_input
                                        .entry(edit_id.clone())
                                        .or_insert_with(|| TextEdit::new(""))
                                })
                                .on_submit(move |s: &mut App, _: &mut Tx| {
                                    s.reply_input(&submit.0, &submit.1)
                                }),
                        ),
                ),
            );
            footer = footer.child(
                dock_button(app, "Submit", None, true, sending, t)
                    .key("dock-submit")
                    .on_press(move |s: &mut App, _: &mut Tx| s.reply_input(&press.0, &press.1)),
            );
        }
        _ => {
            let cancel = (sid.clone(), iid.clone());
            body = body.child(
                row()
                    .px(12.0)
                    .gap(8.0)
                    .items_center()
                    .child(glyph(&icons::WARNING_CIRCLE, 12.0, t.danger))
                    .child(
                        text("This version of Kit can't answer this request. Update Kit, or cancel it.")
                            .font(ui(12.0, 18.0))
                            .color(t.danger)
                            .wrap(),
                    ),
            );
            footer = footer.child(
                dock_button(app, "Cancel", None, false, sending, t)
                    .key("dock-cancel")
                    .on_press(move |s: &mut App, _: &mut Tx| s.reply_cancel(&cancel.0, &cancel.1)),
            );
        }
    }
    let mut dock = col()
        .key(format!("dock:{}", interaction.id))
        .w_full()
        .radius(4.0)
        .fill(t.frame)
        .border(1.0, t.border)
        .border_layout()
        .clip_rounded(4.0)
        .child(header)
        .child(body);
    if has_footer {
        dock = dock.child(footer);
    }
    dock
}

// ---------------------------------------------------------------------------
// File tabs

fn file_pane(app: &App, session: &str, path: &str, t: &Theme) -> El {
    let preview = app.previews.get(&preview_key(session, path));
    let body = match preview {
        Some(p) if p.error.is_some() => col().w_full().px(28.0).py(22.0).child(
            text(p.error.clone().unwrap_or_default())
                .font(ui(13.0, 18.0))
                .color(t.danger)
                .wrap(),
        ),
        Some(p) if p.content.is_some() => {
            let content = p.content.clone().unwrap_or_default();
            let lower = path.to_lowercase();
            if lower.ends_with(".md") || lower.ends_with(".markdown") || lower.ends_with(".mdx") {
                col().w_full().items_center().px(28.0).py(22.0).child(
                    col()
                        .w_full()
                        .max_w(COLUMN)
                        .child(Markdown::new(content).style(t.md.clone()).build(&t.kit)),
                )
            } else {
                col().w_full().px(16.0).py(12.0).child(
                    text(content)
                        .font(mono(12.0, 20.0))
                        .color(t.text)
                        .wrap()
                        .selectable(true),
                )
            }
        }
        _ => row()
            .w_full()
            .py(40.0)
            .justify_center()
            .child(spinner(app, t.muted)),
    };
    let footer = row()
        .w_full()
        .h(28.0)
        .px(12.0)
        .items_center()
        .border_sides([1.0, 0.0, 0.0, 0.0], t.border)
        .border_layout()
        .child(
            text(path.to_owned())
                .font(mono(11.0, 14.0))
                .color(t.muted)
                .truncate_head(),
        );
    col()
        .key(format!("file:{path}"))
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .child(
            col()
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .scroll(ScrollSpec::default())
                .child(body),
        )
        .child(footer)
}

// ---------------------------------------------------------------------------
// Launcher

fn section_label(label: &str, t: &Theme) -> El {
    row().px(10.0).child(
        text(label.to_owned())
            .font(ui_w(10.0, 500.0, 12.0).tracking(1.2))
            .color(t.muted),
    )
}

fn launcher_row(app: &App, info: &SessionInfo, index: usize, now: i64, t: &Theme) -> El {
    let id = info.id.clone();
    let lit = index == app.launcher_highlight;
    // The launcher marks what a session is doing now; a finished turn is its tab's news.
    let mark = marker_of(app, &info.id).filter(|m| *m != Marker::Finished);
    let trailing = match mark {
        Some(Marker::Running) => "running".to_owned(),
        Some(Marker::Waiting) => "waiting".to_owned(),
        _ => parse_time(&info.updated_at)
            .map(|then| relative_time(then, now))
            .unwrap_or_default(),
    };
    let mut line = row()
        .key(format!("launch:{}", info.id))
        .w_full()
        .h(30.0)
        .px(10.0)
        .gap(10.0)
        .radius(3.0)
        .items_center()
        .on_hover(move |s: &mut App| s.launcher_highlight = index)
        .on_press(move |s: &mut App, _: &mut Tx| s.open_session(&id))
        .child(marker(app, mark, t))
        .child(
            text(info.title().to_owned())
                .font(ui(13.0, 16.0))
                .color(t.text)
                .grow(1.0)
                .min_w(0.0)
                .truncate(),
        )
        .child(
            text(info.project().to_owned())
                .font(mono(11.0, 15.0))
                .color(t.muted),
        )
        .child(
            row()
                .w(76.0)
                .justify_end()
                .child(text(trailing).font(ui(12.0, 16.0)).color(t.muted)),
        );
    if lit {
        line = line.fill(t.accent.alpha(0.14));
    }
    line
}

fn launcher(app: &App, t: &Theme) -> El {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let new_session = row()
        .key("launcher-new")
        .h(30.0)
        .px(12.0)
        .gap(8.0)
        .radius(3.0)
        .items_center()
        .w_fit()
        .fill(t.text)
        .on_press(|s: &mut App, _: &mut Tx| s.begin_new_session())
        .child(glyph(&icons::PLUS, 13.0, t.surface))
        .child(
            text("New session")
                .font(ui_w(13.0, 500.0, 16.0))
                .color(t.surface),
        );
    let search = row()
        .w_full()
        .h(32.0)
        .px(10.0)
        .gap(10.0)
        .items_center()
        .radius(3.0)
        .fill(t.raised)
        .border(1.0, t.border)
        .border_layout()
        .on_key_preview(
            |s: &mut App, event: &KeyEvent, _: &mut Tx| match event.key {
                Key::Down => {
                    s.move_launcher(1);
                    true
                }
                Key::Up => {
                    s.move_launcher(-1);
                    true
                }
                _ => false,
            },
        )
        .child(glyph(&icons::MAGNIFYING_GLASS, 14.0, t.muted))
        .child(
            input(&app.search, ui(13.0, 16.0), t)
                .key("launcher-search")
                .label("Search sessions or folders")
                .placeholder("Search sessions or folders", t.muted)
                .on_edit(|s: &mut App| {
                    s.launcher_highlight = 0;
                    &mut s.search
                })
                .on_submit(|s: &mut App, _: &mut Tx| s.accept_launcher()),
        );
    let (active, recent) = app.launcher_sessions();
    let mut sessions = col().w_full().gap(20.0).child(search);
    let mut index = 0;
    for (label, group) in [("ACTIVE", &active), ("RECENT", &recent)] {
        if group.is_empty() {
            continue;
        }
        let mut rows = col().w_full().gap(2.0);
        for info in group.iter() {
            rows = rows.child(launcher_row(app, info, index, now, t));
            index += 1;
        }
        sessions = sessions.child(
            col()
                .w_full()
                .gap(6.0)
                .child(section_label(label, t))
                .child(rows),
        );
    }
    if active.is_empty() && recent.is_empty() {
        let note = if !app.connected {
            app.status.clone()
        } else if app.search.text.trim().is_empty() {
            "No sessions yet".to_owned()
        } else {
            "No sessions match".to_owned()
        };
        sessions = sessions.child(
            row()
                .px(10.0)
                .child(text(note).font(ui(13.0, 16.0)).color(t.muted)),
        );
    }
    let content = col().w(560.0).gap(28.0).child(new_session).child(sessions);
    tile(t).key("launcher").child(
        col()
            .w_full()
            .grow(1.0)
            .min_h(0.0)
            .scroll(ScrollSpec::default())
            .child(
                col()
                    .w_full()
                    .items_center()
                    .pt(150.0)
                    .pb(40.0)
                    .child(content),
            ),
    )
}

// ---------------------------------------------------------------------------
// New session sheet

fn capitalized(word: &str) -> String {
    let mut chars = word.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
        None => String::new(),
    }
}

fn labeled(label: &str, control: El, t: &Theme) -> El {
    col()
        .gap(6.0)
        .child(text(label.to_owned()).font(ui(12.0, 16.0)).color(t.muted))
        .child(control)
}

/// A pop-up's list, hung under the field keyed `anchor`.
fn menu(anchor: &str, width: f32, rows: Vec<El>, t: &Theme) -> El {
    col()
        .key(format!("{anchor}-menu"))
        .w(width)
        .max_h(232.0)
        .radius(4.0)
        .fill(t.surface)
        .border(1.0, t.border)
        .border_layout()
        .shadow(8.0, 24.0, Color::BLACK.alpha(0.4))
        .clip_rounded(4.0)
        .anchored_fit(anchor, Side::Bottom, Align::Start, 4.0)
        .child(
            col()
                .w_full()
                .min_h(0.0)
                .shrink()
                .scroll(ScrollSpec::default())
                .child(col().w_full().padding(4.0).children(rows)),
        )
}

fn menu_row(label: String, note: Option<String>, chosen: bool, t: &Theme) -> El {
    let mut line = row()
        .w_full()
        .h(28.0)
        .px(8.0)
        .gap(8.0)
        .radius(3.0)
        .items_center()
        .hover_fill(t.hover)
        .child(
            text(label)
                .font(ui(13.0, 16.0))
                .color(t.text)
                .grow(1.0)
                .min_w(0.0)
                .truncate(),
        );
    if let Some(note) = note {
        line = line.child(text(note).font(ui(12.0, 16.0)).color(t.muted));
    }
    line.child(if chosen {
        glyph(&icons::CHECK, 12.0, t.text)
    } else {
        el().size(12.0, 12.0)
    })
}

/// The sheet's open pop-up, mounted at the root so it draws over the sheet.
fn sheet_menu(app: &App, sheet: &NewSession, t: &Theme) -> Option<El> {
    match sheet.menu? {
        SheetMenu::Model => {
            let rows = app
                .models
                .iter()
                .filter(|m| m.available)
                .map(|m| {
                    let id = m.id.clone();
                    menu_row(
                        m.name.clone(),
                        Some(m.provider.clone()),
                        m.id == sheet.model,
                        t,
                    )
                    .key(format!("model:{}", m.id))
                    .on_press(move |s: &mut App, _: &mut Tx| s.choose_model(&id))
                })
                .collect();
            Some(menu("sheet-model", 268.0, rows, t))
        }
        SheetMenu::Thinking => {
            let rows = app
                .sheet_levels()
                .into_iter()
                .map(|level| {
                    let pick = level.clone();
                    menu_row(capitalized(&level), None, level == sheet.thinking, t)
                        .key(format!("level:{level}"))
                        .on_press(move |s: &mut App, _: &mut Tx| {
                            if let Some(sheet) = s.sheet.as_mut() {
                                sheet.thinking = pick.clone();
                                sheet.menu = None;
                            }
                        })
                })
                .collect();
            Some(menu("sheet-thinking", 132.0, rows, t))
        }
    }
}

fn new_session_sheet(app: &App, sheet: &NewSession, t: &Theme) -> El {
    let cwd = field(t)
        .child(glyph(&icons::FOLDER_SIMPLE, 14.0, t.muted))
        .child(
            input(&sheet.cwd, mono(12.0, 16.0), t)
                .key("sheet-cwd")
                .label("Working directory")
                .on_edit_opt(|s: &mut App| s.sheet.as_mut().map(|sheet| &mut sheet.cwd))
                .on_submit(|s: &mut App, _: &mut Tx| s.create_session()),
        )
        .child(
            row()
                .key("sheet-choose")
                .h_full()
                .gap(10.0)
                .items_center()
                .on_press(|_: &mut App, tx: &mut Tx| {
                    let mut options = FileDialogOptions::new();
                    options.title = "Choose a working directory".into();
                    options.confirm_label = Some("Choose".into());
                    tx.open_folder(options, |s: &mut App, result, _: &mut Tx| {
                        if let (Ok(Some(path)), Some(sheet)) = (result, s.sheet.as_mut()) {
                            sheet.cwd = TextEdit::new(home_relative(&path.display().to_string()));
                        }
                    });
                })
                .child(el().w(1.0).h(16.0).fill(t.border))
                .child(text("Choose…").font(ui_w(12.0, 500.0, 16.0)).color(t.text)),
        );
    let name = field(t).child(
        input(&sheet.name, ui(13.0, 16.0), t)
            .key("sheet-name")
            .label("Name")
            .placeholder("Optional", t.strong_border)
            .on_edit_opt(|s: &mut App| s.sheet.as_mut().map(|sheet| &mut sheet.name))
            .on_submit(|s: &mut App, _: &mut Tx| s.create_session()),
    );

    let chosen = app.models.iter().find(|m| m.id == sheet.model);
    let model = field(t)
        .key("sheet-model")
        .on_press(|s: &mut App, _: &mut Tx| {
            if let Some(sheet) = s.sheet.as_mut() {
                sheet.menu = if sheet.menu == Some(SheetMenu::Model) {
                    None
                } else {
                    Some(SheetMenu::Model)
                };
            }
        })
        .child(
            text(model_label(app, &sheet.model))
                .font(ui(13.0, 16.0))
                .color(t.text)
                .grow(1.0)
                .min_w(0.0)
                .truncate(),
        )
        .child(
            text(chosen.map(|m| m.provider.clone()).unwrap_or_default())
                .font(ui(12.0, 16.0))
                .color(t.muted),
        )
        .child(glyph(&icons::CARET_UP_DOWN, 12.0, t.muted));
    let thinking = field(t)
        .key("sheet-thinking")
        .on_press(|s: &mut App, _: &mut Tx| {
            if let Some(sheet) = s.sheet.as_mut() {
                sheet.menu = if sheet.menu == Some(SheetMenu::Thinking) {
                    None
                } else {
                    Some(SheetMenu::Thinking)
                };
            }
        })
        .child(
            text(capitalized(&sheet.thinking))
                .font(ui(13.0, 16.0))
                .color(t.text)
                .grow(1.0)
                .min_w(0.0)
                .truncate(),
        )
        .child(glyph(&icons::CARET_UP_DOWN, 12.0, t.muted));

    let on = sheet.temporary;
    let mut switch = row()
        .key("sheet-temporary")
        .size(36.0, 20.0)
        .padding(3.0)
        .radius(3.0)
        .items_center()
        .fill(if on { t.accent } else { t.strong_border })
        .label("Temporary session")
        .on_press(|s: &mut App, _: &mut Tx| {
            if let Some(sheet) = s.sheet.as_mut() {
                sheet.temporary = !sheet.temporary;
            }
        });
    if on {
        switch = switch.justify_end();
    }
    let switch = switch.child(el().size(14.0, 14.0).radius(2.0).fill(if t.dark {
        t.text
    } else {
        t.surface
    }));
    let temporary = row().w_full().gap(10.0).items_center().child(switch).child(
        col()
            .gap(2.0)
            .child(text("Temporary session").font(ui(13.0, 16.0)).color(t.text))
            .child(
                text("Not saved. Gone when you dispose of it or the daemon stops.")
                    .font(ui(12.0, 16.0))
                    .color(t.muted),
            ),
    );

    let cancel = row()
        .key("sheet-cancel")
        .h(28.0)
        .px(12.0)
        .radius(3.0)
        .items_center()
        .fill(t.raised)
        .border(1.0, t.border)
        .border_layout()
        .hover_fill(t.hover)
        .on_press(|s: &mut App, _: &mut Tx| s.sheet = None)
        .child(text("Cancel").font(ui_w(12.0, 500.0, 16.0)).color(t.text));
    let mut create = row()
        .key("sheet-create")
        .h(28.0)
        .px(12.0)
        .gap(8.0)
        .radius(3.0)
        .items_center()
        .fill(t.text)
        .border(1.0, t.text)
        .border_layout()
        .on_press(|s: &mut App, _: &mut Tx| s.create_session());
    if sheet.busy {
        create = create.child(spinner(app, t.surface));
    }
    create = create.child(
        text("Create")
            .font(ui_w(12.0, 500.0, 16.0))
            .color(t.surface),
    );

    let mut card = col()
        .key("new-session-sheet")
        .w(460.0)
        .gap(18.0)
        .padding(24.0)
        .radius(4.0)
        .fill(t.surface)
        .border(1.0, t.border)
        .border_layout()
        .shadow(18.0, 48.0, Color::BLACK.alpha(0.5))
        .modal(true, |s: &mut App| s.sheet = None)
        .child(
            text("New session")
                .font(ui_w(15.0, 600.0, 20.0))
                .color(t.text),
        )
        .child(labeled("Working directory", cwd, t))
        .child(labeled("Name", name, t))
        .child(
            row()
                .w_full()
                .gap(12.0)
                .child(labeled("Model", model, t).grow(1.0).min_w(0.0))
                .child(labeled("Thinking", thinking, t).w(132.0)),
        )
        .child(temporary);
    if let Some(error) = &sheet.error {
        card = card.child(
            text(error.clone())
                .font(ui(12.0, 16.0))
                .color(t.danger)
                .wrap(),
        );
    }
    card = card.child(el().w_full().h(1.0).fill(t.border)).child(
        row()
            .w_full()
            .gap(8.0)
            .justify_end()
            .child(cancel)
            .child(create),
    );
    col()
        .key("sheet-scrim")
        .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
        .items_center()
        .pt(180.0)
        .fill(Color::BLACK.alpha(0.45))
        .child(card)
}

// ---------------------------------------------------------------------------
// Open file palette

fn palette(app: &App, t: &Theme) -> El {
    let Some(palette) = &app.palette else {
        return el();
    };
    let matches = app.palette_matches();
    let search = row()
        .w_full()
        .h(48.0)
        .px(16.0)
        .gap(12.0)
        .items_center()
        .border_sides([0.0, 0.0, 1.0, 0.0], t.border)
        .border_layout()
        .child(glyph(&icons::MAGNIFYING_GLASS, 16.0, t.muted))
        .child(
            input(&palette.query, ui(14.0, 20.0), t)
                .key("palette-search")
                .label("Open a workspace file")
                .placeholder("Open a workspace file…", t.muted)
                .on_edit_opt(|s: &mut App| {
                    s.palette.as_mut().map(|p| {
                        p.highlighted = 0;
                        &mut p.query
                    })
                })
                .on_submit(|s: &mut App, _: &mut Tx| s.accept_palette()),
        );
    let mut list = col().w_full().padding(6.0).gap(0.0);
    if matches.is_empty() {
        let note = if app.file_index.contains_key(&palette.session) {
            "No files match"
        } else {
            "Loading files…"
        };
        list = list.child(
            row()
                .h(28.0)
                .px(14.0)
                .items_center()
                .child(text(note).font(ui(13.0, 16.0)).color(t.muted)),
        );
    }
    for (index, entry) in matches.iter().enumerate() {
        let (name, folder) = match entry.path.rsplit_once('/') {
            Some((folder, name)) => (name, folder),
            None => (entry.path.as_str(), ""),
        };
        let (session, path) = (palette.session.clone(), entry.path.clone());
        let mut line = row()
            .key(format!("match:{}", entry.path))
            .w_full()
            .h(28.0)
            .px(14.0)
            .gap(12.0)
            .radius(3.0)
            .items_center()
            .on_hover(move |s: &mut App| {
                if let Some(p) = s.palette.as_mut() {
                    p.highlighted = index;
                }
            })
            .on_press(move |s: &mut App, _: &mut Tx| s.open_file(&session, &path))
            .child(text(name.to_owned()).font(mono(12.0, 16.0)).color(t.text))
            .child(
                text(folder.to_owned())
                    .font(ui(12.0, 16.0))
                    .color(t.muted)
                    .grow(1.0)
                    .min_w(0.0)
                    .truncate_head(),
            );
        if index == palette.highlighted {
            line = line.fill(t.accent.alpha(0.14));
        }
        list = list.child(line);
    }
    let panel = col()
        .key("file-palette")
        .w(640.0)
        .radius(4.0)
        .fill(t.surface)
        .border(1.0, t.border)
        .border_layout()
        .shadow(18.0, 48.0, Color::BLACK.alpha(0.5))
        .clip_rounded(4.0)
        .modal(true, |s: &mut App| s.palette = None)
        .on_key_preview(
            |s: &mut App, event: &KeyEvent, _: &mut Tx| match event.key {
                Key::Down => {
                    s.move_palette(1);
                    true
                }
                Key::Up => {
                    s.move_palette(-1);
                    true
                }
                _ => false,
            },
        )
        .child(search)
        .child(
            col()
                .w_full()
                .max_h(348.0)
                .scroll(ScrollSpec::default())
                .child(list),
        );
    col()
        .key("palette-layer")
        .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
        .items_center()
        .pt(126.0)
        .child(panel)
}

// ---------------------------------------------------------------------------

fn on_key(app: &mut App, event: &KeyEvent, _: &mut Tx) -> bool {
    if event.key == Key::Escape {
        return app.dismiss_overlay() || app.dock_key(event);
    }
    if event.is_command('n') {
        app.begin_new_session();
        return true;
    }
    if event.is_command('t') {
        app.show_launcher();
        return true;
    }
    if event.is_command('o') {
        app.show_palette();
        return true;
    }
    if event.is_command('w') {
        app.close_front();
        return true;
    }
    app.dock_key(event)
}

fn main() {
    // The 14 pt traffic lights sit 16 pt in, centred in the 44 pt chrome row.
    let chrome = Chrome {
        full_size_content: true,
        traffic_lights: Some((16.0, 15.0)),
        drag_regions: true,
    };
    rune::App::new(AppSpec {
        fonts: JETBRAINS_MONO,
        families: ("system-ui", "JetBrains Mono"),
        min_size: Some((720.0, 480.0)),
        scenes: fixtures::SCENES,
        setup: Some(setup),
        poll: Some(poll),
        on_key: Some(on_key),
        ..AppSpec::new("Kit", (1280.0, 820.0), init, view)
    })
    .chrome(chrome)
    .transparent(true)
    // The designs are drawn without font smoothing's dilation; On reads a weight heavier.
    .font_smoothing(rune::FontSmoothing::Off)
    .run();
}
