//! A clipped, offset view of a screen: the only thing drawing code holds.
//!
//! A window is a rectangle and a pointer, copied by value and made fresh
//! every frame. Everything written through one is clipped to it, so a widget
//! that draws past its edge writes nothing rather than over its neighbour.
//! Measurement allocates nothing; committed printing can grow the screen's
//! pool for an unseen grapheme longer than six bytes. The screen owns that
//! storage.
//!
//! What this file will never hold: a retained tree, a parent pointer, an
//! event, a focus model, or state that survives the frame. A window is a
//! value; if something must be remembered between frames, the caller
//! remembers it.

const std = @import("std");
const morse = @import("dependencies.zig").morse;
const aegis = @import("dependencies.zig").aegis;
const cellmod = @import("cell.zig");
const geom = @import("geom.zig");
const joins = @import("joins.zig");
const textmod = @import("text.zig");
const Target = @import("pool.zig").Target;

const Cell = cellmod.Cell;
const Link = cellmod.Link;
const Style = cellmod.Style;

pub fn WindowApi(comptime screen_module: type) type {
    return struct {
        const Screen = screen_module.Screen;

        /// A rectangle of cells.
        pub const Rect = geom.Rect;
        /// A place on the grid.
        pub const Point = geom.Point;
        /// How big something is, in cells.
        pub const Size = geom.Size;

        // Cooperation inside the package; this namespace is not exported by visor.
        pub const internal = struct {
            /// The glyphs a frame is drawn with on a screen measured by
            /// `measure`: `given`, a named set's own replaced where they do
            /// not measure one column.
            pub fn borderGlyphs(given: Window.Border.Glyphs, measure: textmod.Measure) Window.Border.Glyphs {
                if (measure.ambiguous == .narrow) return given;
                const sets = [_]Window.Border.Glyphs{ .single, .rounded, .double, .heavy };
                var drawn = given;
                inline for (
                    .{ "horizontal", "vertical", "top_left", "top_right", "bottom_left", "bottom_right" },
                    .{ "-", "|", "+", "+", "+", "+" },
                ) |name, ascii| {
                    var defaults: [sets.len][]const u8 = undefined;
                    for (sets, &defaults) |set, *default| default.* = @field(set, name);
                    @field(drawn, name) = textmod.fallback(@field(given, name), &defaults, ascii, measure);
                }
                return drawn;
            }

            /// `Window.write` of one glyph with no link in every cell of
            /// `area`, the glyph checked once for all of them.
            pub fn writeOver(w: Window, area: Rect, glyph: []const u8, style: Style) Screen.DrawError!void {
                return writeEvery(w, area, .{ .cols = 1, .rows = 1 }, glyph, style);
            }

            /// `writeOver` at every `step` of `area` from its first cell, the
            /// cells between left as they are. As with `write`, a glyph is
            /// clipped by the window and not by the area, and one wider than
            /// its step is written over by the next.
            pub fn writeEvery(w: Window, area: Rect, step: Size, glyph: []const u8, style: Style) Screen.DrawError!void {
                aegis.assert.invariant(!step.isEmpty(), "each glyph is a step past the last");
                const inside = area.intersect(.fromSize(w.size()));
                if (inside.isEmpty()) return;
                const text = (try screen_module.internal.printable(glyph, w.own_screen.measure)) orelse return;
                // One cell serves every place unless an ink styles each apart,
                // the glyph is pooled, or measured by codepoint it takes a
                // cell for each part.
                const whole = text.measure.method != .wcwidth or textmod.combinesOnly(text.bytes);
                const same: ?Cell = if (w.own_ink == null and whole and text.bytes.len <= Cell.Text.max_inline) Window.inlineCell(text, style) else null;
                var row = inside.row;
                while (row < inside.bottom()) : (row +|= step.rows) {
                    var col = inside.col;
                    while (col < inside.right()) : (col +|= step.cols) {
                        if (same) |c| try w.placeChecked(col, row, c) else try w.writePrintable(col, row, text, style, .none);
                    }
                }
            }
        };

        /// An offset, clipped view of a `Screen`.
        pub const Window = struct {
            /// Private: the grid this is a view of.
            own_screen: *Screen,
            /// Private: where the view is and how big, in the screen's own coordinates,
            /// already clipped to it.
            own_rect: Rect,
            /// Private: what every cell written through this window is drawn in, or null
            /// for the style it was written in. Children inherit it. A pointer, so
            /// the window a widget is handed stays three words, and the ink is the
            /// caller's to keep for as long as the window is used.
            own_ink: ?*const Ink = null,

            /// The borrowed screen owner. Its lifetime and resize stay with its owner.
            /// Recreate windows after the screen is resized.
            pub fn screen(w: Window) *Screen {
                return w.own_screen;
            }

            /// The rectangle already clipped to that screen, by value.
            pub fn rect(w: Window) Rect {
                return w.own_rect;
            }

            /// The borrowed drawing policy, or null for each cell's own style.
            pub fn ink(w: Window) ?*const Ink {
                return w.own_ink;
            }

            /// A program's look, applied to every cell a window writes: the style a
            /// cell asked for, turned into the style it is drawn in, knowing where
            /// on the screen it lands and what it holds.
            ///
            /// It is how a program whose look depends on where a cell is (every
            /// other row dimmed, a region faded in) or that watches what is written
            /// (to light what is drawn in a bright style) draws widgets that know
            /// nothing of it, straight into the screen. It is called once for each
            /// grapheme a window writes and for each cell a fill or a border writes,
            /// and never for a cell a scroll moves; with no ink a write costs one
            /// branch more.
            pub const Ink = struct {
                /// The program's own, handed back on every call.
                ctx: *anyopaque,
                /// The style a stroke is drawn in.
                apply: *const fn (ctx: *anyopaque, stroke: Stroke) Style,

                /// One cell about to be written.
                pub const Stroke = struct {
                    /// Where, in the screen's own coordinates.
                    col: u16,
                    /// The row, in the screen's own coordinates.
                    row: u16,
                    /// How many columns it covers.
                    cols: u16,
                    /// What it holds: a grapheme, or a space for a blank.
                    text: []const u8,
                    /// The style it was written in.
                    style: Style,
                };
            };

            /// The same view, drawing in `ink`.
            pub fn inked(w: Window, drawing: ?*const Ink) Window {
                var out = w;
                out.own_ink = drawing;
                return out;
            }

            /// The style a cell written at a place of this window is drawn in.
            fn styled(w: Window, col: u16, row: u16, span: u16, text: []const u8, style: Style) Style {
                const drawing = w.own_ink orelse return style;
                return drawing.apply(drawing.ctx, .{
                    .col = w.own_rect.col + col,
                    .row = w.own_rect.row + row,
                    .cols = span,
                    .text = text,
                    .style = style,
                });
            }

            /// Text with one style and one link.
            pub const Segment = struct {
                /// The text, which may hold newlines.
                text: []const u8,
                /// The style every cluster of it draws in.
                style: Style = .{},
                /// The OSC 8 target every cluster of it belongs to.
                link: Link = .none,
            };

            /// Where printing stopped, and whether it overflowed.
            pub const Print = struct {
                /// The column printing stopped at, in the window's coordinates.
                col: u16 = 0,
                /// The row it stopped on.
                row: u16 = 0,
                /// Whether something did not fit: text past the last row, the rest
                /// of a line under `.none`, or a cluster wider than the window.
                overflow: bool = false,
            };

            /// Where to start, how to wrap, and whether to write anything.
            pub const PrintOptions = struct {
                /// The column to start at, in the window's coordinates.
                col: u16 = 0,
                /// The row to start on.
                row: u16 = 0,
                /// How a line that does not fit is broken.
                wrap: textmod.Wrap = .grapheme,
                /// Whether to write the cells, or only work out where they would
                /// have gone. Measurement (`false`) never allocates; committing can
                /// allocate for previously unseen graphemes longer than six bytes.
                commit: bool = true,
            };

            /// Offset, size, and a border drawn as the child is made.
            pub const ChildOptions = struct {
                /// How far right of the parent's left edge.
                col: u16 = 0,
                /// How far below the parent's top edge.
                row: u16 = 0,
                /// How wide, or null for the rest of the parent.
                cols: ?u16 = null,
                /// How tall, or null for the rest of the parent.
                rows: ?u16 = null,
                /// A border drawn around the child, which then names the inside of
                /// it.
                border: Border = .{},
            };

            /// Where a border is drawn and with which glyphs.
            pub const Border = struct {
                /// Which sides get a line.
                where: Where = .none,
                /// The six glyphs a box is made of.
                glyphs: Glyphs = .single,
                /// The style they are drawn in.
                style: Style = .{},
                /// Whether the lines join the box-drawing lines they are drawn
                /// over: boxes that overlap by a row or a column share it, and
                /// a corner on another's side is a tee. What was drawn there
                /// before is what they join, so a frame whose boxes move is
                /// cleared first. A cell two boxes share is in the style of the
                /// later one. A window of one row or one column joins nothing.
                join: bool = false,

                /// Which sides of a window carry a line.
                pub const Where = packed struct(u4) {
                    /// The line above.
                    top: bool = false,
                    /// The line below.
                    bottom: bool = false,
                    /// The line to the left.
                    left: bool = false,
                    /// The line to the right.
                    right: bool = false,

                    /// No line at all.
                    pub const none: Where = .{};
                    /// A line on every side.
                    pub const all: Where = .{ .top = true, .bottom = true, .left = true, .right = true };

                    /// Whether any side carries one.
                    pub fn any(w: Where) bool {
                        return w.top or w.bottom or w.left or w.right;
                    }
                };

                /// The six glyphs a box is made of: two lines and four corners.
                /// Where the screen measures ambiguous characters wide, the
                /// lines and corners of the sets named here take two columns
                /// and `-`, `|` and `+` are drawn for them; any other glyph
                /// is drawn as given.
                /// Inline printable clusters; invalid or oversized glyphs are skipped.
                pub const Glyphs = struct {
                    /// The horizontal line, used above and below.
                    horizontal: []const u8 = "\u{2500}",
                    /// The vertical line, used left and right.
                    vertical: []const u8 = "\u{2502}",
                    /// The top-left corner.
                    top_left: []const u8 = "\u{250c}",
                    /// The top-right corner.
                    top_right: []const u8 = "\u{2510}",
                    /// The bottom-left corner.
                    bottom_left: []const u8 = "\u{2514}",
                    /// The bottom-right corner.
                    bottom_right: []const u8 = "\u{2518}",

                    /// A plain box.
                    pub const single: Glyphs = .{};
                    /// A box with rounded corners.
                    pub const rounded: Glyphs = .{
                        .top_left = "\u{256d}",
                        .top_right = "\u{256e}",
                        .bottom_left = "\u{2570}",
                        .bottom_right = "\u{256f}",
                    };
                    /// A box drawn twice.
                    pub const double: Glyphs = .{
                        .horizontal = "\u{2550}",
                        .vertical = "\u{2551}",
                        .top_left = "\u{2554}",
                        .top_right = "\u{2557}",
                        .bottom_left = "\u{255a}",
                        .bottom_right = "\u{255d}",
                    };
                    /// A box in heavy lines.
                    pub const heavy: Glyphs = .{
                        .horizontal = "\u{2501}",
                        .vertical = "\u{2503}",
                        .top_left = "\u{250f}",
                        .top_right = "\u{2513}",
                        .bottom_left = "\u{2517}",
                        .bottom_right = "\u{251b}",
                    };
                };
            };

            /// How many columns the window is.
            pub fn cols(w: Window) u16 {
                return w.own_rect.cols;
            }

            /// How many rows the window is.
            pub fn rows(w: Window) u16 {
                return w.own_rect.rows;
            }

            /// How big the window is.
            pub fn size(w: Window) Size {
                return w.own_rect.size();
            }

            /// A sub-window, clipped to this one, with an optional border drawn as
            /// it is made.
            ///
            /// A border is drawn on the edges of the rectangle the options ask for
            /// and the window that comes back is the inside of it, so a caller draws
            /// into the child without knowing whether there is a frame around it.
            /// Everything is clipped: a child asked for outside the parent comes
            /// back empty rather than wrong.
            pub fn child(w: Window, options: ChildOptions) Window {
                const asked: Rect = .{
                    .col = w.own_rect.col +| options.col,
                    .row = w.own_rect.row +| options.row,
                    .cols = options.cols orelse (w.own_rect.cols -| options.col),
                    .rows = options.rows orelse (w.own_rect.rows -| options.row),
                };
                const outer = asked.intersect(w.own_rect);
                var c: Window = .{ .own_screen = w.own_screen, .own_rect = outer, .own_ink = w.own_ink };
                if (!options.border.where.any() or outer.isEmpty()) return c;

                c.drawBorder(options.border);
                const b = options.border.where;
                var inner = outer;
                if (b.top) {
                    inner.row +|= 1;
                    inner.rows -|= 1;
                }
                if (b.bottom) inner.rows -|= 1;
                if (b.left) {
                    inner.col +|= 1;
                    inner.cols -|= 1;
                }
                if (b.right) inner.cols -|= 1;
                return .{ .own_screen = w.own_screen, .own_rect = inner, .own_ink = w.own_ink };
            }

            /// The sub-window over `r`, a rectangle in this window's own cells —
            /// what `Layout.split` and `Layout.repeat` hand back for an area made
            /// with `Rect.fromSize(w.size())` — clipped to this one.
            pub fn sub(w: Window, r: Rect) Window {
                return w.child(.{ .col = r.col, .row = r.row, .cols = r.cols, .rows = r.rows });
            }

            /// One cell, in this window's coordinates, clipped by its whole extent.
            /// Stale or foreign handles return `InvalidHandle`; malformed cells return `InvalidCell`.
            pub fn writeOwnedCell(w: Window, col: u16, row: u16, c: Cell) Screen.CellError!void {
                return w.placeChecked(col, row, try w.own_screen.cell(c));
            }

            /// `writeOwnedCell` for a cell the screen has already checked.
            fn placeChecked(w: Window, col: u16, row: u16, checked: Cell) Screen.HandleError!void {
                if (!w.fitsCell(col, row, checked)) return;
                var drawn = checked;
                if (w.own_ink != null) {
                    // The ink is the program's, and what it did for the cell
                    // before may have replaced the pools this one names.
                    if (checked.link != .none and w.own_screen.target(checked.link) == null) return error.InvalidHandle;
                    drawn.style = cellmod.canonical(w.styled(col, row, checked.width(), try w.own_screen.textOf(&checked), checked.style));
                }
                screen_module.internal.placeCell(w.own_screen, w.own_rect.col + col, w.own_rect.row + row, drawn);
            }

            /// A source-terminal cell, clipped by its full extent. See Screen's
            /// writeOwnedCellUnchecked preconditions; handles are always checked.
            pub fn writeOwnedCellUnchecked(w: Window, col: u16, row: u16, c: Cell) Screen.HandleError!void {
                _ = try w.own_screen.textOf(&c);
                if (c.link != .none and w.own_screen.target(c.link) == null) return error.InvalidHandle;
                if (!w.fitsCell(col, row, c)) return;
                var drawn = c;
                if (w.own_ink != null) drawn.style = cellmod.canonical(w.styled(col, row, c.width(), try w.own_screen.textOf(&c), c.style));
                try w.own_screen.writeOwnedCellUnchecked(w.own_rect.col + col, w.own_rect.row + row, drawn);
            }

            /// Copies a cell from another screen into this window.
            /// The cell must still belong to the source's current pool generations.
            pub fn copyCell(w: Window, source: *const Screen, col: u16, row: u16, c: Cell) Screen.DrawError!void {
                const checked = try source.cell(c);
                if (!w.fitsCell(col, row, checked)) return;
                var drawn = checked;
                if (w.own_ink != null) drawn.style = cellmod.canonical(w.styled(col, row, checked.width(), try source.textOf(&checked), checked.style));
                try w.own_screen.copyCell(source, w.own_rect.col + col, w.own_rect.row + row, drawn);
            }

            /// What is there, or null outside the window.
            pub fn readCell(w: Window, col: u16, row: u16) ?Cell {
                if (col >= w.own_rect.cols or row >= w.own_rect.rows) return null;
                return w.own_screen.readCell(w.own_rect.col + col, w.own_rect.row + row);
            }

            /// A grapheme measured and placed only when its whole extent fits.
            pub fn write(
                w: Window,
                col: u16,
                row: u16,
                grapheme: []const u8,
                style: Style,
                link: Link,
            ) Screen.DrawError!void {
                if (link != .none and w.own_screen.target(link) == null) return error.InvalidHandle;
                const text = (try screen_module.internal.printable(grapheme, w.own_screen.measure)) orelse return;
                return w.writePrintable(col, row, text, style, link);
            }

            /// `write` for a cluster `Graphemes` found, `span` columns wide by
            /// the screen's method.
            fn writeCluster(w: Window, col: u16, row: u16, cluster: []const u8, span: u16, style: Style, link: Link) Screen.DrawError!void {
                if (link != .none and w.own_screen.target(link) == null) return error.InvalidHandle;
                const text = screen_module.internal.printableCluster(cluster, span, w.own_screen.measure) orelse return;
                return w.writePrintable(col, row, text, style, link);
            }

            /// A cluster already checked and measured, placed where its whole
            /// extent fits.
            fn writePrintable(w: Window, col: u16, row: u16, text: screen_module.internal.Printable, style: Style, link: Link) Screen.DrawError!void {
                if (!w.fits(col, row, text.cols, 1)) return;
                const drawn = if (w.own_ink == null) style else w.styled(col, row, text.cols, text.bytes, style);
                return screen_module.internal.writePrintable(w.own_screen, w.own_rect.col + col, w.own_rect.row + row, text, drawn, link);
            }

            // A window owns placement clipping; Screen owns handle checks and tails.
            fn fits(w: Window, col: u16, row: u16, span: u16, height: u16) bool {
                return col < w.cols() and row < w.rows() and @as(u32, col) + span <= w.cols() and @as(u32, row) + height <= w.rows();
            }
            fn fitsCell(w: Window, col: u16, row: u16, c: Cell) bool {
                return cellmod.internal.fits(c, col, row, w.size());
            }

            /// A grapheme drawn `scale` cells tall and `scale` times its width
            /// across, in this window's coordinates. The block has to fit inside
            /// the window, or nothing is written and the answer is false.
            pub fn writeScaled(
                w: Window,
                col: u16,
                row: u16,
                grapheme: []const u8,
                style: Style,
                link: Link,
                scale: u3,
            ) Screen.DrawError!bool {
                if (link != .none and w.own_screen.target(link) == null) return error.InvalidHandle;
                const text = (try screen_module.internal.printable(grapheme, w.own_screen.measure)) orelse return false;
                const tall: u16 = @max(scale, 1);
                const wide: u16 = text.cols;
                if (col >= w.own_rect.cols or row >= w.own_rect.rows) return false;
                if (@as(u32, col) + @as(u32, wide) * tall > w.own_rect.cols) return false;
                if (@as(u32, row) + tall > w.own_rect.rows) return false;
                const drawn = if (w.own_ink == null) style else w.styled(col, row, wide * tall, text.bytes, style);
                return screen_module.internal.writeScaledPrintable(w.own_screen, w.own_rect.col + col, w.own_rect.row + row, text, drawn, link, scale);
            }

            /// A rectangle of one cell, in this window's coordinates. A wide or
            /// scaled cell is laid one whole block after another, as `Screen.fill`.
            /// Stale or foreign handles return `InvalidHandle` before any cell changes.
            pub fn fill(w: Window, area: Rect, c: Cell) Screen.CellError!void {
                const checked = try w.own_screen.cell(c);
                const inside = area.intersect(.fromSize(w.size()));
                if (inside.isEmpty()) return;
                if (w.own_ink != null or (!c.isTail() and c.shape.kind != .spacer_head and (c.width() > 1 or c.rows() > 1))) {
                    // Multi-cell fills use the same extent check as direct placement.
                    // The fill's own rectangle is the boundary, not just the window.
                    const bounded = w.sub(inside);
                    const step = cellmod.internal.footprint(c);
                    var row = inside.row;
                    while (row < inside.bottom()) : (row +|= step.rows) {
                        var col = inside.col;
                        while (col < inside.right()) : (col +|= step.cols) try bounded.placeChecked(col - inside.col, @intCast(row - inside.row), checked);
                    }
                    return;
                }
                try w.own_screen.fill(.{
                    .col = w.own_rect.col + inside.col,
                    .row = w.own_rect.row + inside.row,
                    .cols = inside.cols,
                    .rows = inside.rows,
                }, c);
            }

            /// Every cell of the window blank and default.
            pub fn clear(w: Window) void {
                w.fill(.fromSize(w.size()), .blank(.{})) catch aegis.assert.never("a default blank holds no handle and a space");
            }

            /// The window's rows moved by `n`, the vacated rows blank. A positive
            /// `n` moves the contents up.
            pub fn scroll(w: Window, n: i32) void {
                w.own_screen.scroll(w.own_rect, n);
            }

            /// Runs of styled, linked text laid into the window, wrapped.
            ///
            /// With `commit = false`, only measures and never allocates. Committed
            /// printing can allocate when it interns a previously unseen grapheme
            /// longer than six bytes, by the same rule as `Screen.write`. A newline
            /// always ends a row; a word break swallows the spaces it broke at, and
            /// looks ahead within one segment, so a word split across two segments
            /// breaks at the join. A word longer than a whole row begins where it
            /// stands and goes on in the rows after, as in `wrap`: the rows `wrap`
            /// counts are the rows filled here, at every width. Spaces that begin
            /// a line are printed: they are its indentation. Under `.none` the
            /// rest of a line that does not fit
            /// is dropped, in the segments after it too, up to the newline that
            /// begins the next row. Under the other two a cluster wider than the
            /// window has a row of its own, the one `wrap` gives it, left as
            /// it was, and `overflow` is true.
            pub fn print(w: Window, segments: []const Segment, options: PrintOptions) Screen.DrawError!Print {
                var run: PrintRun = .{ .at = .{ .col = options.col, .row = options.row } };
                if (w.own_rect.isEmpty()) {
                    run.at.overflow = segments.len != 0;
                    return run.at;
                }
                for (segments) |segment| try w.printOne(segment, options, &run);
                return run.at;
            }

            /// One run.
            pub fn printSegment(w: Window, segment: Segment, options: PrintOptions) Screen.DrawError!Print {
                return w.print(&.{segment}, options);
            }

            /// The columns a string takes, by this screen's measure.
            pub fn width(w: Window, str: []const u8) u16 {
                return textmod.width(str, w.own_screen.measure);
            }

            /// A mouse report in this window's own coordinates, or null when it fell
            /// outside.
            ///
            /// Cells only. A report in pixels is refused rather than divided: the
            /// terminal has already done the rounding for the cell report, and the
            /// division a caller would have to do here is wrong wherever the
            /// terminal pads its text area or rounds its cell metrics.
            pub fn hit(w: Window, mouse: morse.MouseEvent) ?Point {
                if (mouse.pixels) return null;
                if (mouse.x == 0 or mouse.y == 0) return null;
                const col = mouse.x - 1;
                const row = mouse.y - 1;
                if (col < w.own_rect.col or row < w.own_rect.row) return null;
                if (col >= w.own_rect.right() or row >= w.own_rect.bottom()) return null;
                return .{ .col = @intCast(col - w.own_rect.col), .row = @intCast(row - w.own_rect.row) };
            }

            /// The OSC 8 target under a cell of the window, or null: what a click
            /// there opens. A cell carries its link, so nothing has to remember
            /// where the links were drawn. The target borrows from the screen's
            /// growable link pool: interning links, compaction, resize or destruction
            /// can invalidate its slices. `Screen.dupeTarget` makes a retained copy.
            pub fn linkAt(w: Window, col: u16, row: u16) ?Target {
                if (col >= w.own_rect.cols or row >= w.own_rect.rows) return null;
                const at_col = w.own_rect.col + col;
                const at_row = w.own_rect.row + row;
                const head = w.own_screen.headOf(at_col, at_row) orelse Point{ .col = at_col, .row = at_row };
                const c = w.own_screen.readCell(head.col, head.row) orelse return null;
                return w.own_screen.target(c.link);
            }

            /// The text of one row of the window from column `from` up to `to`, as
            /// the terminal shows it: each grapheme once, a wide one taken whole
            /// when the range starts on its covered column, and the blanks at the
            /// end left off. What a selection copies.
            pub fn copyText(w: Window, out: *std.Io.Writer, row: u16, from: u16, to: u16) std.Io.Writer.Error!void {
                if (row >= w.own_rect.rows) return;
                const end = @min(to, w.own_rect.cols);
                const at_row = w.own_rect.row + row;
                var spaces: usize = 0;
                var col = from;
                while (col < end) : (col += 1) {
                    const at_col = w.own_rect.col + col;
                    const c = w.own_screen.readCell(at_col, at_row) orelse break;
                    var text: []const u8 = undefined;
                    if (c.isTail()) {
                        if (col != from) continue;
                        const head = w.own_screen.headOf(at_col, at_row) orelse continue;
                        text = w.own_screen.textAt(head.col, head.row);
                    } else text = w.own_screen.textOf(&c) catch @panic("invalid cell in screen");
                    if (std.mem.eql(u8, text, " ")) {
                        spaces += 1;
                        continue;
                    }
                    try out.splatByteAll(' ', spaces);
                    spaces = 0;
                    try out.writeAll(text);
                }
            }

            /// Where the terminal's cursor should end the frame, in this window's
            /// coordinates.
            pub fn showCursor(w: Window, col: u16, row: u16) void {
                if (col >= w.own_rect.cols or row >= w.own_rect.rows) return;
                w.own_screen.cursor.col = w.own_rect.col + col;
                w.own_screen.cursor.row = w.own_rect.row + row;
                w.own_screen.cursor.visible = true;
            }

            /// No cursor this frame.
            pub fn hideCursor(w: Window) void {
                w.own_screen.cursor.visible = false;
            }

            /// The shape the terminal draws its cursor as.
            pub fn setCursorShape(w: Window, shape: morse.CursorShape) void {
                w.own_screen.cursor.shape = shape;
            }

            //=====================================================================
            // Printing.
            //=====================================================================

            /// Where one `print` is, carried from one segment to the next.
            const PrintRun = struct {
                at: Print,
                /// The line was cut at the edge under `.none`: nothing more of it is
                /// written, whichever segment it comes in.
                cut: bool = false,
            };

            /// One segment, continuing from wherever the last one stopped.
            fn printOne(
                w: Window,
                segment: Segment,
                options: PrintOptions,
                run: *PrintRun,
            ) Screen.DrawError!void {
                const at = &run.at;
                if (at.row >= w.own_rect.rows) {
                    at.overflow = at.overflow or segment.text.len != 0;
                    return;
                }
                // Where in the text the iterator's string starts: at the newline
                // that ends a line which was cut.
                var base: usize = 0;
                if (run.cut) {
                    base = std.mem.findScalar(u8, segment.text, '\n') orelse return;
                    run.cut = false;
                }
                // Whether the next cluster that is not a space begins a word.
                var between = true;
                var it: textmod.Graphemes = .init(segment.text[base..]);
                while (it.nextAt()) |found| {
                    const g = found.bytes;
                    const start = base + found.start;
                    if (textmod.isLineBreak(g)) {
                        between = true;
                        at.col = 0;
                        at.row += 1;
                        if (at.row >= w.own_rect.rows) {
                            at.overflow = true;
                            return;
                        }
                        continue;
                    }
                    // A space where the row is full is the break itself, as in
                    // `wrap`: it takes no cell. The row ends when something
                    // else does not fit in it, so no row a break began starts
                    // with the spaces broken at.
                    const space = g.len == 1 and g[0] == ' ';
                    const begins = between and !space;
                    between = space;
                    if (options.wrap == .word and space and at.col >= w.own_rect.cols) continue;
                    // A word longer than any row is cut wherever it begins, so
                    // it begins here.
                    if (options.wrap == .word and begins) {
                        const word = wordWidth(w, segment.text[start..]);
                        if (@as(u32, at.col) + word > w.own_rect.cols and word <= w.own_rect.cols) {
                            at.col = 0;
                            at.row += 1;
                            if (at.row >= w.own_rect.rows) {
                                at.overflow = true;
                                return;
                            }
                        }
                    }
                    const cluster = textmod.graphemeWidth(g, w.own_screen.measure);
                    if (cluster == 0) continue;
                    if (@as(u32, at.col) + cluster > w.own_rect.cols) {
                        switch (options.wrap) {
                            .none => {
                                at.overflow = true;
                                base = std.mem.findScalarPos(u8, segment.text, start, '\n') orelse {
                                    run.cut = true;
                                    return;
                                };
                                it = .init(segment.text[base..]);
                                continue;
                            },
                            // At the start of a row there is no better row
                            // to go to.
                            .grapheme, .word => if (at.col != 0) {
                                at.col = 0;
                                at.row += 1;
                                if (at.row >= w.own_rect.rows) {
                                    at.overflow = true;
                                    return;
                                }
                            },
                        }
                    }
                    // Wider than any row: it has one of its own, as in `wrap`,
                    // with nothing drawn on it.
                    if (cluster > w.own_rect.cols) {
                        at.overflow = true;
                        at.col = w.own_rect.cols;
                        continue;
                    }
                    if (options.commit) try w.writeCluster(at.col, at.row, g, cluster, segment.style, segment.link);
                    at.col += cluster;
                }
            }

            /// How wide the word `text` begins with is, read no further than says
            /// that it is wider than the window.
            fn wordWidth(w: Window, text: []const u8) u32 {
                var columns: u32 = 0;
                var it: textmod.Graphemes = .init(text);
                while (columns <= w.own_rect.cols) {
                    const g = it.next() orelse break;
                    if (textmod.isLineBreak(g) or (g.len == 1 and g[0] == ' ')) break;
                    columns += textmod.graphemeWidth(g, w.own_screen.measure);
                }
                return columns;
            }

            /// The lines and corners a bordered child is framed with.
            fn drawBorder(w: Window, border: Border) void {
                const b = border.where;
                const last_col = w.own_rect.cols -| 1;
                const last_row = w.own_rect.rows -| 1;
                const glyphs = internal.borderGlyphs(border.glyphs, w.own_screen.measure);
                if (border.join and last_col != 0 and last_row != 0) return w.joinBorder(b, glyphs, border.style);

                const line = if (b.top or b.bottom) w.borderCell(glyphs.horizontal, border.style) else null;
                const side = if (b.left or b.right) w.borderCell(glyphs.vertical, border.style) else null;
                if (b.top) w.fillLine(0, line);
                if (b.bottom and last_row != 0) w.fillLine(last_row, line);
                if (b.left) w.fillColumn(0, side);
                if (b.right and last_col != 0) w.fillColumn(last_col, side);

                if (b.top and b.left) w.put(0, 0, w.borderCell(glyphs.top_left, border.style));
                if (b.top and b.right) w.put(last_col, 0, w.borderCell(glyphs.top_right, border.style));
                if (b.bottom and b.left) w.put(0, last_row, w.borderCell(glyphs.bottom_left, border.style));
                if (b.bottom and b.right) w.put(last_col, last_row, w.borderCell(glyphs.bottom_right, border.style));
            }

            /// A border whose every cell is what it makes with the cell it goes
            /// on, so each is drawn once: a corner is no line crossing another.
            fn joinBorder(w: Window, b: Border.Where, glyphs: Border.Glyphs, style: Style) void {
                const last_col = w.own_rect.cols - 1;
                const last_row = w.own_rect.rows - 1;
                for (0..w.own_rect.cols) |i| {
                    // safe: a column of the window
                    const col: u16 = @intCast(i);
                    const corner = (col == 0 and b.left) or (col == last_col and b.right);
                    if (corner) continue;
                    if (b.top) w.putJoined(col, 0, glyphs.horizontal, style);
                    if (b.bottom) w.putJoined(col, last_row, glyphs.horizontal, style);
                }
                for (0..w.own_rect.rows) |i| {
                    // safe: a row of the window
                    const row: u16 = @intCast(i);
                    const corner = (row == 0 and b.top) or (row == last_row and b.bottom);
                    if (corner) continue;
                    if (b.left) w.putJoined(0, row, glyphs.vertical, style);
                    if (b.right) w.putJoined(last_col, row, glyphs.vertical, style);
                }
                if (b.top and b.left) w.putJoined(0, 0, glyphs.top_left, style);
                if (b.top and b.right) w.putJoined(last_col, 0, glyphs.top_right, style);
                if (b.bottom and b.left) w.putJoined(0, last_row, glyphs.bottom_left, style);
                if (b.bottom and b.right) w.putJoined(last_col, last_row, glyphs.bottom_right, style);
            }

            /// A border's glyph, joined with the one at its place.
            fn putJoined(w: Window, col: u16, row: u16, glyph: []const u8, style: Style) void {
                const there = w.readCell(col, row) orelse return;
                const under = there.text.inlineSlice() orelse "";
                w.put(col, row, w.borderCell(joins.join(under, glyph), style));
            }

            /// A row of one cell.
            fn fillLine(w: Window, row: u16, c: ?Cell) void {
                var col: u16 = 0;
                while (col < w.own_rect.cols) : (col += 1) w.put(col, row, c);
            }

            /// A column of one cell.
            fn fillColumn(w: Window, col: u16, c: ?Cell) void {
                var row: u16 = 0;
                while (row < w.own_rect.rows) : (row += 1) w.put(col, row, c);
            }

            /// The cell a border's glyph is drawn as, checked once for every
            /// place it goes, or null for one that is refused: longer than a
            /// cell holds, where an allocation would be a surprise, or not one
            /// cluster drawn in a column or two.
            fn borderCell(w: Window, glyph: []const u8, style: Style) ?Cell {
                if (glyph.len > Cell.Text.max_inline) return null;
                const span = screen_module.internal.glyphColumns(w.own_screen, glyph);
                if (span == 0 or span > 2) return null;
                return inlineCell(.{ .bytes = glyph, .cols = span, .measure = w.own_screen.measure }, style);
            }

            /// The cell of a cluster already checked that fits inside one,
            /// one or two columns wide.
            fn inlineCell(text: screen_module.internal.Printable, style: Style) Cell {
                aegis.assert.invariant(text.cols == 1 or text.cols == 2, "a cell's cluster is one or two columns");
                return .{
                    .text = .inlined(text.bytes),
                    .style = cellmod.canonical(style),
                    .shape = .{
                        .kind = if (text.cols == 2) .wide else .narrow,
                        .drift = textmod.drifts(text.bytes, text.cols, text.measure),
                    },
                };
            }

            /// A border's cell at a place; one that was refused leaves the
            /// place as it was.
            fn put(w: Window, col: u16, row: u16, c: ?Cell) void {
                w.placeChecked(col, row, c orelse return) catch aegis.assert.never("a border's cell is inline and has no link, so it names no handle");
            }
        };
    };
}
