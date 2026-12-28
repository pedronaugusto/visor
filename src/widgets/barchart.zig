//! Named values as bars, standing up or lying down.
//!
//! The bars are blocks, an eighth of a cell at a time, so a value a twentieth
//! of the largest is still visible. A bar chart with no labels and a width of
//! one is a sparkline with a scale; the difference is that this one names
//! what each bar is.
//!
//! Where ambiguous characters are wide a block would take two columns, and a
//! cell is `#`, or `.` when less than half of it is full.

const std = @import("std");
const aegis = @import("../dependencies.zig").aegis;
const corpus = @import("shakedown").corpus;
const visor = @import("base.zig");

const layout = @import("layout.zig");
const Direction = layout.Direction;
const Style = visor.Style;

/// The eight heights a cell of a standing bar can be drawn at.
const heights = [8][]const u8{
    "\u{2581}", "\u{2582}", "\u{2583}", "\u{2584}",
    "\u{2585}", "\u{2586}", "\u{2587}", "\u{2588}",
};

/// The eight widths a cell of a lying bar can be drawn at.
const widths = [8][]const u8{
    "\u{258f}", "\u{258e}", "\u{258d}", "\u{258c}",
    "\u{258b}", "\u{258a}", "\u{2589}", "\u{2588}",
};

/// One bar: what it is worth, what it is called, and what it says.
pub const Bar = struct {
    /// How tall or how long the bar is.
    value: u64,
    /// The name under it, cut at the bar's width, or beside it when the bars
    /// lie down.
    label: []const u8 = "",
    /// Text drawn on the bar itself, cut at the width of a standing bar.
    /// Null draws the value in decimal.
    text: ?[]const u8 = null,
    /// The style the bar draws in.
    style: Style = .{},
};

/// Named values as bars.
pub const BarChart = struct {
    /// The bars, in order. Not read when there are `groups`.
    bars: []const Bar = &.{},
    /// The bars in groups, each with a name of its own, in place of `bars`.
    groups: []const Group = &.{},
    /// Cells left empty between two groups.
    group_gap: u16 = 2,
    /// What a full-length bar is worth. Null takes the largest bar.
    max: ?u64 = null,
    /// How thick a bar is, across the axis it grows along.
    bar_width: u16 = 1,
    /// Cells left empty between two bars.
    bar_gap: u16 = 1,
    /// Which way the bars grow.
    direction: Direction = .vertical,
    /// The style the labels draw in.
    label_style: Style = .{},
    /// The style the text on a bar draws in.
    text_style: Style = .{ .reverse = true },
    /// Whether a bar carries its value. Off leaves the bars plain. A decimal
    /// that does not fit whole is left out, because a number cut short is
    /// another number: a standing bar needs a `bar_width` of its digits.
    show_values: bool = true,

    /// Bars that belong together: the same measure of several things, or
    /// several measures of one.
    pub const Group = struct {
        /// The bars, in order.
        bars: []const Bar,
        /// The name of the group: under its bars and centred there, cut at
        /// their width, or on a row over them when they lie down.
        label: []const u8 = "",
    };

    /// Draws every bar that fits.
    pub fn draw(c: BarChart, win: visor.Window) visor.DrawError!void {
        const alone = [_]Group{.{ .bars = c.bars }};
        const groups: []const Group = if (c.groups.len != 0) c.groups else &alone;
        var bars: usize = 0;
        for (groups) |g| bars += g.bars.len;
        if (win.rect().isEmpty() or bars == 0) return;
        var top = c.max orelse 0;
        if (c.max == null) for (groups) |g| for (g.bars) |b| {
            top = @max(top, b.value);
        };
        if (top == 0) top = 1;
        switch (c.direction) {
            .vertical => try c.drawStanding(win, groups, top),
            .horizontal => try c.drawLying(win, groups, top),
        }
    }

    /// Bars that grow upward from the bottom row, their labels under them and
    /// their groups' under those.
    fn drawStanding(c: BarChart, win: visor.Window, groups: []const Group, top: u64) visor.DrawError!void {
        var labelled = false;
        var named = false;
        for (groups) |g| {
            if (g.label.len != 0) named = true;
            for (g.bars) |b| {
                if (b.label.len != 0) labelled = true;
            }
        }
        var rows = win.rows();
        const name_row: ?u16 = if (named and rows > 1) rows - 1 else null;
        rows = name_row orelse rows;
        const label_row: ?u16 = if (labelled and rows > 1) rows - 1 else null;
        rows = label_row orelse rows;
        const measure = win.screen().measure;

        var col: u16 = 0;
        for (groups) |g| {
            if (g.bars.len == 0) continue;
            if (col >= win.cols()) return;
            const from = col;
            var to = from;
            for (g.bars) |b| {
                if (col >= win.cols()) break;
                const scaled: u64 = @intCast(@as(u128, @min(b.value, top)) * rows * 8 / top);
                const whole: u16 = @intCast(scaled / 8);
                const part: u16 = @intCast(scaled % 8);
                const thick = @min(c.bar_width, win.cols() - col);
                try visor.writeOver(win, .{ .col = col, .row = rows - whole, .cols = thick, .rows = whole }, visor.eighth(&heights, 8, measure), b.style);
                if (part != 0) try visor.writeOver(win, .{ .col = col, .row = rows - whole - 1, .cols = thick, .rows = 1 }, visor.eighth(&heights, part, measure), b.style);
                if (c.show_values) try c.drawValue(win.child(.{ .col = col, .row = rows - 1, .cols = c.bar_width, .rows = 1 }), b);
                if (label_row) |r| try c.drawLabel(win, b.label, col, r, c.bar_width);
                to = col + thick;
                col +|= c.bar_width +| c.bar_gap;
            }
            if (name_row) |r| try c.drawLabel(win, g.label, from, r, to - from);
            col = to +| c.group_gap;
        }
    }

    /// Bars that grow rightward, one row each, their labels to the left.
    fn drawLying(c: BarChart, win: visor.Window, groups: []const Group, top: u64) visor.DrawError!void {
        var label_width: u16 = 0;
        for (groups) |g| for (g.bars) |b| {
            label_width = @max(label_width, win.width(b.label));
        };
        if (label_width >= win.cols()) return;
        if (label_width != 0) label_width += 1;
        const cols = win.cols() -| label_width;
        if (cols == 0) return;
        const measure = win.screen().measure;

        var row: u16 = 0;
        for (groups) |g| {
            if (g.bars.len == 0) continue;
            if (g.label.len != 0) {
                _ = try win.child(.{ .row = row, .rows = 1 }).printSegment(.{ .text = g.label, .style = c.label_style }, .{ .wrap = .none });
                row +|= 1;
            }
            var to = row;
            for (g.bars) |b| {
                if (row >= win.rows()) return;
                const scaled: u64 = @intCast(@as(u128, @min(b.value, top)) * cols * 8 / top);
                const whole: u16 = @intCast(@min(scaled / 8, cols));
                const part: u16 = @intCast(scaled % 8);
                const thick = @min(c.bar_width, win.rows() - row);
                try visor.writeOver(win, .{ .col = label_width, .row = row, .cols = whole, .rows = thick }, visor.eighth(&widths, 8, measure), b.style);
                if (part != 0 and whole < cols) try visor.writeOver(win, .{ .col = label_width + whole, .row = row, .cols = 1, .rows = thick }, visor.eighth(&widths, part, measure), b.style);
                if (label_width != 0) {
                    _ = try win.child(.{ .row = row, .cols = label_width - 1, .rows = 1 }).printSegment(
                        .{ .text = b.label, .style = c.label_style },
                        .{ .wrap = .none },
                    );
                }
                if (c.show_values) try c.drawValue(win.child(.{ .col = label_width, .row = row, .cols = cols, .rows = 1 }), b);
                to = row + thick;
                row +|= c.bar_width +| c.bar_gap;
            }
            row = to +| c.group_gap;
        }
    }

    /// What a bar says about itself, in the one row of the bar it has.
    fn drawValue(c: BarChart, place: visor.Window, b: Bar) visor.DrawError!void {
        var digits: [20]u8 = undefined;
        const text = b.text orelse decimal: {
            const whole = std.mem.print(&digits, "{d}", .{b.value}) catch aegis.assert.never("20 bytes hold any u64 in decimal");
            if (whole.len > place.cols()) return;
            break :decimal whole;
        };
        _ = try place.printSegment(.{ .text = text, .style = c.text_style }, .{ .wrap = .none });
    }

    /// A bar's name, centred under it and cut at its `room` columns.
    fn drawLabel(
        c: BarChart,
        win: visor.Window,
        text: []const u8,
        col: u16,
        row: u16,
        room: u16,
    ) visor.DrawError!void {
        if (text.len == 0) return;
        const taken = visor.widthWithin(text, room, win.screen().measure);
        _ = try win.child(.{ .col = col, .row = row, .cols = room, .rows = 1 }).printSegment(
            .{ .text = text, .style = c.label_style },
            .{ .col = layout.offset(room, taken, .center), .wrap = .none },
        );
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const Harness = @import("../testing/widget_harness.zig").Harness;
const text_access = @import("../testing/widget_harness.zig").text_access;

test "standing bars grow from the bottom row with their labels under them" {
    var h: Harness = try .init(testing.allocator, 8, 4);
    defer h.deinit();
    try (BarChart{
        .bars = &.{
            .{ .value = 8, .label = "a" },
            .{ .value = 16, .label = "b" },
            .{ .value = 24, .label = "c" },
        },
        .max = 24,
        .show_values = false,
    }).draw(h.window());
    try h.expectFrame(
        \\    █
        \\  █ █
        \\█ █ █
        \\a b c
        \\
    );
}

test "a bar wider than one cell is drawn as many" {
    var h: Harness = try .init(testing.allocator, 8, 2);
    defer h.deinit();
    try (BarChart{
        .bars = &.{ .{ .value = 1 }, .{ .value = 1 } },
        .bar_width = 3,
        .show_values = false,
    }).draw(h.window());
    try h.expectFrame(
        \\███ ███
        \\███ ███
        \\
    );
}

test "a bar checks its glyphs once, however thick and long it is" {
    var h: Harness = try .init(testing.allocator, 40, 20);
    defer h.deinit();
    for ([_]Direction{ .vertical, .horizontal }) |direction| {
        // Half the room, and an eighth of a cell more.
        var before = text_access.reads();
        try (BarChart{ .bars = &.{.{ .value = 9 }}, .max = 16, .direction = direction, .show_values = false }).draw(h.window().child(.{ .cols = 2, .rows = 2 }));
        const one = text_access.since(before);
        const length: u64 = if (direction == .vertical) 20 else 40;
        before = text_access.reads();
        try (BarChart{ .bars = &.{.{ .value = length * 4 + 1 }}, .max = length * 8, .bar_width = 7, .direction = direction, .show_values = false }).draw(h.window());
        try expect.equal(one, text_access.since(before));
    }
}

test "a maximum u64 bar scales without overflow" {
    var h: Harness = try .init(testing.allocator, 1, 2);
    defer h.deinit();
    try (BarChart{
        .bars = &.{.{ .value = std.math.maxInt(u64) }},
        .show_values = false,
    }).draw(h.window());
    try h.expectFrame(
        \\█
        \\█
        \\
    );
}

test "lying bars run rightward from their labels" {
    var h: Harness = try .init(testing.allocator, 10, 3);
    defer h.deinit();
    try (BarChart{
        .bars = &.{
            .{ .value = 3, .label = "one" },
            .{ .value = 6, .label = "two" },
        },
        .max = 6,
        .direction = .horizontal,
        .bar_gap = 1,
        .show_values = false,
    }).draw(h.window());
    try h.expectFrame(
        \\one ███
        \\
        \\two ██████
        \\
    );
}

test "a bar carries its value unless told not to" {
    var h: Harness = try .init(testing.allocator, 4, 2);
    defer h.deinit();
    try (BarChart{ .bars = &.{.{ .value = 42 }}, .bar_width = 2 }).draw(h.window());
    try h.expectFrame(
        \\██
        \\42
        \\
    );
}

test "a standing bar's value and label stay inside its width" {
    var h: Harness = try .init(testing.allocator, 6, 2);
    defer h.deinit();
    // Neither number fits in one column, and the gap between the bars stays.
    try (BarChart{ .bars = &.{ .{ .value = 123 }, .{ .value = 45 } }, .max = 100_000 }).draw(h.window());
    try h.expectFrame("\n\n");

    h.window().clear();
    try (BarChart{ .bars = &.{ .{ .value = 4 }, .{ .value = 45 }, .{ .value = 9, .text = "lots" } }, .max = 100_000 }).draw(h.window());
    try h.expectFrame("\n4   l\n");

    var wide: Harness = try .init(testing.allocator, 8, 2);
    defer wide.deinit();
    try (BarChart{
        .bars = &.{ .{ .value = 0, .label = "alpha" }, .{ .value = 0, .label = "beta\nrate" } },
        .bar_width = 3,
        .show_values = false,
    }).draw(wide.window());
    try wide.expectFrame("\nalp bet\n");
}

test "a lying bar's value is drawn whole or not at all, and takes no row but its own" {
    var h: Harness = try .init(testing.allocator, 6, 2);
    defer h.deinit();
    const bars = [_]Bar{ .{ .value = 1234, .label = "up" }, .{ .value = 7, .label = "on", .text = "a\nb" } };
    try (BarChart{ .bars = &bars, .max = 100_000, .direction = .horizontal, .bar_gap = 0 }).draw(h.window());
    try h.expectFrame("up\non a\n");
}

test "lying bars start after the widest label, measured the way the screen measures" {
    var h: Harness = try .initMeasured(testing.allocator, 8, 1, .wcwidth);
    defer h.deinit();
    try (BarChart{
        .bars = &.{.{ .value = 2, .label = sign }},
        .max = 2,
        .direction = .horizontal,
        .show_values = false,
    }).draw(h.window());
    _ = try h.frame();
    // The label is one column measured by codepoint: the bar starts after
    // it and the space beside it.
    try testing.expectEqualStrings(" ", h.term.screen().textAt(1, 0));
    try testing.expect(!std.mem.eql(u8, " ", h.term.screen().textAt(2, 0)));
}

const sign = "\u{26a0}\u{fe0f}";

test "a lying bar chart refuses a label gutter wider than the window" {
    var h = try Harness.init(testing.allocator, 2, 1);
    defer h.deinit();
    try (BarChart{ .direction = .horizontal, .bars = &.{.{ .label = corpus.repeat("x", std.math.maxInt(u16)), .value = 1 }} }).draw(h.window());
    try testing.expect(!h.screen.damage.any());
}

test "a bar label centred beyond the coordinate edge draws nothing" {
    var screen = try visor.Screen.init(testing.allocator, .{ .cols = std.math.maxInt(u16), .rows = 1 });
    defer screen.deinit();
    try (BarChart{ .bars = &.{} }).drawLabel(screen.window(), "x", std.math.maxInt(u16) - 1, 0, std.math.maxInt(u16));
    try testing.expect(!screen.damage.any());
}

test "bars in groups stand closer to each other than to the next group" {
    var h: Harness = try .init(testing.allocator, 12, 5);
    defer h.deinit();
    const groups = [_]BarChart.Group{
        .{ .label = "one", .bars = &.{ .{ .value = 1, .label = "a" }, .{ .value = 2, .label = "b" } } },
        .{ .label = "none", .bars = &.{} },
        .{ .label = "second", .bars = &.{ .{ .value = 3, .label = "a" }, .{ .value = 1, .label = "b" }, .{ .value = 2 } } },
    };
    // One largest bar for all of them.
    const chart: BarChart = .{ .groups = &groups, .bars = &.{.{ .value = 900 }}, .bar_gap = 0, .bar_width = 2, .show_values = false };
    try chart.draw(h.window());
    try h.expectFrame(
        \\      ██
        \\  ██  ██  ██
        \\████  ██████
        \\a b   a b
        \\one   second
        \\
    );
    // A group the window cuts has its name under what is left of it.
    var narrow: Harness = try .init(testing.allocator, 8, 5);
    defer narrow.deinit();
    try chart.draw(narrow.window());
    try narrow.expectFrame(
        \\      ██
        \\  ██  ██
        \\████  ██
        \\a b   a
        \\one   se
        \\
    );
}

test "groups of lying bars have their names over them" {
    var h: Harness = try .init(testing.allocator, 6, 7);
    defer h.deinit();
    try (BarChart{
        .groups = &.{
            .{ .label = "first\nx", .bars = &.{ .{ .value = 1, .label = "a" }, .{ .value = 2, .label = "b" } } },
            .{ .bars = &.{.{ .value = 4, .label = "c" }} },
        },
        .direction = .horizontal,
        .bar_gap = 0,
        .group_gap = 1,
        .show_values = false,
    }).draw(h.window());
    try h.expectFrame("first\na █\nb ██\n\nc ████\n\n\n");
}
