//! A proportion, as a bar across a rectangle or as a line one row tall.
//!
//! Both draw the part of a cell a fraction lands inside rather than rounding
//! it away, so a gauge at one per cent of a twenty-column window shows
//! something. The eighths are glyphs in the bar's own style, not a
//! background, so a gauge reads the same on a terminal with no colour. Where
//! ambiguous characters are wide, blocks are `#`, and `.` for a part under
//! half a cell.

const std = @import("std");
const corpus = @import("shakedown").corpus;
const visor = @import("base.zig");

const layout = @import("layout.zig");
const Style = visor.Style;

/// The eight widths a cell of a horizontal bar can be drawn at, an eighth
/// to a whole.
const eighths = [8][]const u8{
    "\u{258f}", "\u{258e}", "\u{258d}", "\u{258c}",
    "\u{258b}", "\u{258a}", "\u{2589}", "\u{2588}",
};

/// A proportion, as a bar across a rectangle.
pub const Gauge = struct {
    /// How full, from zero to one. Clamped.
    ratio: f64,
    /// Text drawn over the middle row. Null for none.
    label: ?[]const u8 = null,
    /// The style the empty part draws in.
    style: Style = .{},
    /// The style the bar draws in.
    filled_style: Style = .{},
    /// The style the label draws in. Null follows the bar's.
    label_style: ?Style = null,
    /// Whether a fraction of a cell is drawn as a part-width block. Off
    /// rounds to whole cells, which is what a terminal with no block glyphs
    /// wants.
    partial_cells: bool = true,

    /// Draws the bar over every row of the window.
    pub fn draw(g: Gauge, win: visor.Window) visor.DrawError!void {
        if (win.rect().isEmpty()) return;
        const cols = win.cols();
        const clamped = @min(@max(g.ratio, 0), 1);
        const scaled = clamped * @as(f64, @floatFromInt(cols)) * 8;
        const total: u32 = @intFromFloat(@round(scaled));
        const whole: u16 = @intCast(@min(total / 8, cols));
        const part: u16 = if (g.partial_cells) @intCast(total % 8) else 0;

        const measure = win.screen().measure;
        // Each cell is written once, so a gauge that has not moved changes
        // nothing.
        const rows = win.rows();
        try visor.writeOver(win, .{ .cols = whole, .rows = rows }, visor.eighth(&eighths, 8, measure), g.filled_style);
        var empty = whole;
        if (part != 0 and whole < cols) {
            try visor.writeOver(win, .{ .col = whole, .cols = 1, .rows = rows }, visor.eighth(&eighths, part, measure), g.filled_style);
            empty += 1;
        }
        try win.fill(.{ .col = empty, .cols = cols - empty, .rows = rows }, .blank(g.style));

        if (g.label) |text| {
            const taken = @min(win.width(text), cols);
            _ = try win.printSegment(
                .{ .text = text, .style = g.label_style orelse g.filled_style },
                .{
                    .col = layout.offset(cols, taken, .center),
                    .row = win.rows() / 2,
                    .wrap = .none,
                },
            );
        }
    }
};

const default_filled = "\u{2501}";
const default_unfilled = "\u{2500}";

/// A proportion, as a line one row tall.
pub const LineGauge = struct {
    /// How full, from zero to one. Clamped.
    ratio: f64,
    /// Text drawn to the left of the line. Null for none.
    label: ?[]const u8 = null,
    /// The glyph the full part is drawn with. The default is `#` where
    /// ambiguous characters are wide.
    filled: []const u8 = default_filled,
    /// The glyph the empty part is drawn with. The default is `-` where
    /// ambiguous characters are wide.
    unfilled: []const u8 = default_unfilled,
    /// The style the full part draws in.
    filled_style: Style = .{},
    /// The style the empty part draws in.
    unfilled_style: Style = .{ .dim = true },
    /// The style the label draws in.
    label_style: Style = .{},

    /// Draws the label and the line on the window's first row.
    pub fn draw(g: LineGauge, win: visor.Window) visor.DrawError!void {
        if (win.rect().isEmpty()) return;
        var col: u16 = 0;
        if (g.label) |text| {
            const at = try win.printSegment(
                .{ .text = text, .style = g.label_style },
                .{ .wrap = .none },
            );
            col = @min(at.col +| 1, win.cols());
        }
        const room = win.cols() -| col;
        const clamped = @min(@max(g.ratio, 0), 1);
        const full: u16 = @intFromFloat(@round(clamped * @as(f64, @floatFromInt(room))));
        const measure = win.screen().measure;
        const filled = visor.fallback(g.filled, &.{default_filled}, "#", measure);
        const unfilled = visor.fallback(g.unfilled, &.{default_unfilled}, "-", measure);
        try visor.writeOver(win, .{ .col = col, .cols = full, .rows = 1 }, filled, g.filled_style);
        try visor.writeOver(win, .{ .col = col + full, .cols = room - full, .rows = 1 }, unfilled, g.unfilled_style);
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const Harness = @import("../testing/widget_harness.zig").Harness;
const text_access = @import("../testing/widget_harness.zig").text_access;

test "a gauge fills whole cells and draws the eighth that is left over" {
    var h: Harness = try .init(testing.allocator, 8, 1);
    defer h.deinit();
    // Five and a half cells of eight.
    try (Gauge{ .ratio = 5.5 / 8.0 }).draw(h.window());
    try h.expectFrame(
        \\█████▌
        \\
    );
}

test "a gauge that has not moved changes nothing, and one that has blanks what it left" {
    var h: Harness = try .init(testing.allocator, 8, 3);
    defer h.deinit();
    const gauge: Gauge = .{ .ratio = 5.5 / 8.0, .style = .{ .bg = .ansi(.blue) } };
    try gauge.draw(h.window());
    h.screen.damage.clear();
    try gauge.draw(h.window());
    try testing.expect(!h.screen.damage.any());
    try (Gauge{ .ratio = 2.0 / 8.0 }).draw(h.window());
    try h.expectFrame(
        \\██
        \\██
        \\██
        \\
    );
}

test "a gauge checks the glyphs of its bar once, however many cells they fill" {
    var h: Harness = try .init(testing.allocator, 200, 10);
    defer h.deinit();
    const small = h.window().child(.{ .cols = 4, .rows = 1 });
    // A bar of whole cells and a part of one, in both.
    var before = text_access.reads();
    try (Gauge{ .ratio = 2.5 / 4.0 }).draw(small);
    const bar = text_access.since(before);
    before = text_access.reads();
    try (Gauge{ .ratio = 100.5 / 200.0 }).draw(h.window());
    try expect.equal(bar, text_access.since(before));

    before = text_access.reads();
    try (LineGauge{ .ratio = 0.5 }).draw(small);
    const line = text_access.since(before);
    before = text_access.reads();
    try (LineGauge{ .ratio = 0.5 }).draw(h.window());
    try expect.equal(line, text_access.since(before));
}

test "a gauge told not to draw partial cells rounds to whole ones" {
    var h: Harness = try .init(testing.allocator, 8, 1);
    defer h.deinit();
    try (Gauge{ .ratio = 5.5 / 8.0, .partial_cells = false }).draw(h.window());
    try h.expectFrame(
        \\█████
        \\
    );
}

test "a gauge at nothing and at everything" {
    var h: Harness = try .init(testing.allocator, 4, 1);
    defer h.deinit();
    try (Gauge{ .ratio = -1 }).draw(h.window());
    try h.expectFrame("\n");
    try (Gauge{ .ratio = 2 }).draw(h.window());
    try h.expectFrame(
        \\████
        \\
    );
}

test "a gauge's label sits in the middle of its rows" {
    var h: Harness = try .init(testing.allocator, 8, 3);
    defer h.deinit();
    try (Gauge{ .ratio = 1, .label = "50%" }).draw(h.window());
    try h.expectFrame(
        \\████████
        \\██50%███
        \\████████
        \\
    );
}

test "a line gauge puts its label first and the line after it" {
    var h: Harness = try .init(testing.allocator, 12, 1);
    defer h.deinit();
    try (LineGauge{ .ratio = 0.5, .label = "cpu" }).draw(h.window());
    try h.expectFrame(
        \\cpu ━━━━────
        \\
    );
}

test "the label is centred the way the screen measures it" {
    var h: Harness = try .initMeasured(testing.allocator, 5, 1, .wcwidth);
    defer h.deinit();
    try (Gauge{ .ratio = 0, .label = sign ++ "ok" }).draw(h.window());
    _ = try h.frame();
    // Three columns in five: one either side.
    try testing.expectEqualStrings(sign, h.term.screen().textAt(1, 0));
}

const sign = "\u{26a0}\u{fe0f}";

test "a full-width line gauge label leaves no room for its gap" {
    var screen = try visor.Screen.init(testing.allocator, .{ .cols = std.math.maxInt(u16), .rows = 1 });
    defer screen.deinit();
    try (LineGauge{ .ratio = 0.5, .label = corpus.repeat("x", std.math.maxInt(u16)) }).draw(screen.window());
    try testing.expectEqualStrings("x", screen.textAt(std.math.maxInt(u16) - 1, 0));
}
