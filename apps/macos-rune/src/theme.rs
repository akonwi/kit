//! Kit's default theme, from the tokens in the Kit App Paper file.
//!
//! The Paper tokens are the source of the colours and type. `kit` is the
//! same theme mapped onto rune-kit's palette, for the components this app
//! takes from it (Markdown).

use rune::color::hex;
use rune::{Color, TextStyle};
use rune_kit::{Kit, MarkdownStyle, PaletteSeed};

#[derive(Clone)]
pub struct Theme {
    pub dark: bool,
    /// Tiles and sheets.
    pub surface: Color,
    /// Fields and wells on a surface.
    pub raised: Color,
    pub hover: Color,
    /// The window frame around the tiles.
    pub frame: Color,
    pub frame_hover: Color,
    pub border: Color,
    pub strong_border: Color,
    pub text: Color,
    pub muted: Color,
    pub accent: Color,
    pub success: Color,
    pub warning: Color,
    pub danger: Color,
    /// The fill of a message the person sent.
    pub user: Color,
    /// The fill of a chip in the transcript and the session bar.
    pub chip: Color,
    pub kit: Kit,
    /// How transcript prose and Markdown previews are set.
    pub md: MarkdownStyle,
}

fn h(s: &str) -> Color {
    hex(s).expect("a valid Kit token")
}

impl Theme {
    pub fn new(dark: bool) -> Self {
        let mut t = if dark {
            Self {
                dark,
                surface: h("#090909"),
                raised: h("#0F0F0F"),
                hover: h("#161616"),
                frame: h("#141414"),
                frame_hover: h("#1C1C1C"),
                border: h("#2E2E2E"),
                strong_border: h("#585858"),
                text: h("#F2F2F2"),
                muted: h("#A1A1A1"),
                accent: h("#5596FF"),
                success: h("#65DA84"),
                warning: h("#FF9A59"),
                danger: h("#FF9088"),
                user: h("#16233A"),
                chip: h("#1A1A1A"),
                kit: Kit::from_palette(PaletteSeed {
                    bg: h("#090909"),
                    fg: h("#F2F2F2"),
                    accent: h("#5596FF"),
                }),
                md: MarkdownStyle::neutral(true),
            }
        } else {
            Self {
                dark,
                surface: h("#FFFFFF"),
                raised: h("#F6F6F6"),
                hover: h("#EFEFEF"),
                frame: h("#F1F1F1"),
                frame_hover: h("#E9E9E9"),
                border: h("#DBDBDB"),
                strong_border: h("#ABABAB"),
                text: h("#121212"),
                muted: h("#525252"),
                accent: h("#2965E9"),
                success: h("#006915"),
                warning: h("#B54A00"),
                danger: h("#98181F"),
                // The raised colour under 12% of the accent, as the Swift app mixes it.
                user: h("#DDE5F4"),
                chip: h("#EBEBEB"),
                kit: Kit::from_palette(PaletteSeed {
                    bg: h("#FFFFFF"),
                    fg: h("#121212"),
                    accent: h("#2965E9"),
                }),
                md: MarkdownStyle::neutral(false),
            }
        };
        let k = &mut t.kit;
        k.c.bg_base = t.surface;
        k.c.bg_deep = t.frame;
        k.c.page = t.frame;
        k.c.layer_01 = t.raised;
        k.c.layer_02 = t.hover;
        k.c.layer_03 = t.frame_hover;
        k.c.text_base = t.text;
        k.c.text_muted = t.muted;
        k.c.text_faint = t.strong_border;
        k.c.text_accent = t.accent;
        k.c.border_muted = t.border;
        k.c.border_base = t.border;
        k.c.border_strong = t.strong_border;
        k.c.border_focus = t.accent;
        k.c.bg_accent = t.accent;
        k.c.hover = t.hover;
        k.c.pressed = t.frame_hover;
        k.c.success.fg = t.success;
        k.c.success.icon = t.success;
        k.c.warning.fg = t.warning;
        k.c.danger.fg = t.danger;
        k.c.danger.icon = t.danger;
        k.radius = rune_kit::Radius {
            xs: 2.0,
            sm: 3.0,
            md: 4.0,
            lg: 4.0,
            xl: 4.0,
            ..k.radius
        };
        k.ty.ui = ui(13.0, 16.0);
        k.ty.ui_medium = ui_w(13.0, 500.0, 16.0);
        k.ty.ui_compact = ui(12.0, 16.0);
        k.ty.small = ui(12.0, 16.0);
        k.ty.small_medium = ui_w(12.0, 500.0, 16.0);
        k.ty.body = ui(14.0, 22.0);
        k.ty.body_medium = ui_w(14.0, 600.0, 22.0);
        k.ty.mono = mono(12.0, 18.0);
        // Paragraphs sit 10 pt apart; code is a bordered card on the raised colour.
        t.md = MarkdownStyle::from_kit(&t.kit)
            .text(t.text)
            .muted(t.muted)
            .body_font(ui(14.0, 22.0))
            .paragraph_margin(0.0, 10.0)
            .inline_code_bg(t.chip)
            .code_block(t.raised, t.border)
            .code_block_radius(4.0)
            .code_block_font(mono(12.0, 18.0))
            .rule(t.border)
            .quote_rule(t.border);
        t
    }
}

/// The interface font at `size` on a `line` point line.
pub const fn ui(size: f32, line: f32) -> TextStyle {
    TextStyle::new(size, 400.0).lh(line)
}

pub const fn ui_w(size: f32, weight: f32, line: f32) -> TextStyle {
    TextStyle::new(size, weight).lh(line)
}

/// The monospaced font (JetBrains Mono) at `size` on a `line` point line.
pub const fn mono(size: f32, line: f32) -> TextStyle {
    TextStyle::new(size, 400.0).mono().lh(line)
}

pub const fn mono_w(size: f32, weight: f32, line: f32) -> TextStyle {
    TextStyle::new(size, weight).mono().lh(line)
}

/// `top` laid over `bottom` at `amount`, as one opaque colour.
pub fn mix(bottom: Color, top: Color, amount: f32) -> Color {
    Color {
        r: bottom.r + (top.r - bottom.r) * amount,
        g: bottom.g + (top.g - bottom.g) * amount,
        b: bottom.b + (top.b - bottom.b) * amount,
        a: 1.0,
    }
}
