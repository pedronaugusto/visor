//! What the widgets draw on: the base's names, taken from the files that
//! own them, and which glyph a widget's default is drawn as.
//!
//! A widget reaches the grid, the window and the text measures through
//! here as `visor.Window`, `visor.Rect`, and so on, the same spelling a
//! program using the package writes. It is the one place the widgets look
//! down at the base, and `src/visor.zig`, which re-exports the widgets, is
//! not where they look: the base is a layer under them and never imports
//! them.

const cell = @import("../cell.zig");
const caps = @import("../caps.zig");
const geom = @import("../geom.zig");
const layer = @import("../layer.zig");
const pool = @import("../pool.zig");
const render = @import("../render.zig");
const screen = @import("../screen.zig");
const term = @import("../term.zig");
const text = @import("../text.zig");
const winsize = @import("../winsize.zig");

/// The writers and parsers the package stands on.
pub const morse = @import("../dependencies.zig").morse;

pub const Style = cell.Style;
pub const Color = cell.Color;
pub const Underline = cell.Underline;
pub const Link = cell.Link;

pub const Screen = screen.Screen;
pub const DrawError = screen.Screen.DrawError;
pub const Window = screen.window_api.Window;
/// One glyph in every cell of an area, checked once for all of them.
pub const writeOver = screen.window_api.internal.writeOver;
/// The same, at every step of the area.
pub const writeEvery = screen.window_api.internal.writeEvery;
pub const Rect = geom.Rect;
pub const Size = geom.Size;

pub const Renderer = render.Renderer;
pub const Caps = caps.Caps;

pub const Measure = text.Measure;
pub const Wrap = text.Wrap;
pub const Graphemes = text.Graphemes;
pub const Row = text.Row;
pub const width = text.width;
pub const widthWithin = text.widthWithin;
pub const graphemeWidth = text.graphemeWidth;
pub const wrap = text.wrap;
pub const wrapClusters = text.wrapClusters;
/// `wrap` one row at a time, over a string or over anything else that gives
/// clusters in order.
pub const RowsOf = text.RowsOf;
pub const TextClusters = text.TextClusters;
pub const Cluster = text.Cluster;
pub const fit = text.fit;

/// Where a slice borrowed from a buffer lies in it, kept while it grows.
pub const aliasOffset = pool.aliasOffset;

/// Which glyph is drawn for a widget's default, `text.fallback`: the default
/// where it fits its place, and ASCII where ambiguous characters are wide.
pub const fallback = text.fallback;
/// The same for the six glyphs of a frame.
pub const borderGlyphs = screen.window_api.internal.borderGlyphs;

/// The block for `n` eighths of a cell, one to eight, out of `blocks`: where
/// a block takes two columns, `.` under half a cell and `#` from there.
pub fn eighth(blocks: *const [8][]const u8, n: usize, measure: Measure) []const u8 {
    return fallback(blocks[n - 1], blocks, if (n < 4) "." else "#", measure);
}

/// Whether a block takes one column. Where it does not, what is made of
/// blocks is drawn in braille, which is one column on every terminal.
pub fn drawsBlocks(measure: Measure) bool {
    return measure.ambiguous == .narrow;
}

pub const Layer = layer.Layer;
pub const ImageId = layer.ImageId;
pub const PlacementId = layer.PlacementId;
pub const Layers = layer.Layers;
pub const Pixels = winsize.Pixels;

pub const Term = term.Term;
pub const expectScreensEqual = term.expectScreensEqual;
pub const dumpScreen = term.dumpScreen;
